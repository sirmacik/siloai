package projectsnapshot

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"siloai/core/internal/jsonout"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
	"siloai/core/internal/workspace"
)

const (
	RunFile     = "run.json"
	SnapshotDir = "snapshot"
	ReviewDir   = "review"
	StagingDir  = ".review-new"
	RetiredDir  = ".review-old"
	PatchFile   = "agent.patch"
	MaxRunFile  = 64 * 1024
)

var runIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}$`)

func Warn(msg string) {
	fmt.Fprintf(os.Stderr, "siloai: snapshot: %s\n", msg)
}

func StateRoot() string {
	state := os.Getenv("XDG_STATE_HOME")
	base := ""
	if strings.HasPrefix(state, "/") {
		base = state
	} else {
		home := os.Getenv("HOME")
		if home == "" {
			home, _ = os.UserHomeDir()
		}
		base = filepath.Join(home, ".local", "state")
	}
	return filepath.Join(base, "siloai", "snapshots")
}

func TreeKey(tree string) string {
	sum := sha256.Sum256([]byte(tree))
	return fmt.Sprintf("%x", sum)[:16]
}

func TreeDir(tree string) string {
	return filepath.Join(StateRoot(), TreeKey(tree))
}

func NewRunID(variant string) string {
	stamp := time.Now().UTC().Format("20060102T150405Z")
	var b [3]byte
	_, _ = rand.Read(b[:])
	return fmt.Sprintf("%s-%s-%s", variant, stamp, hex.EncodeToString(b[:]))
}

func CheckRunID(runID string) (string, error) {
	if !runIDPattern.MatchString(runID) {
		return "", fmt.Errorf("snapshot run id %q is not of the form <variant>-<YYYYMMDDTHHMMSSZ>-<hex6>; see: silo snapshot list", runID)
	}
	return runID, nil
}

func CheckLocation(root string, plan map[string]any) error {
	resolvedRoot, err := primitives.ResolvePath(root, false)
	if err != nil {
		return err
	}
	var protected []string
	if t, ok := plan["tree"].(string); ok && t != "" {
		protected = append(protected, t)
	}
	if w, ok := plan["workspace"].(string); ok && w != "" {
		protected = append(protected, w)
	}
	if h, ok := plan["home"].(string); ok && h != "" {
		protected = append(protected, h)
	}
	if anc, ok := plan["ancestor_homes"].([]any); ok {
		for _, a := range anc {
			if s, ok := a.(string); ok && s != "" {
				protected = append(protected, s)
			}
		}
	}
	for _, key := range []string{"silo_dir", "state_dir"} {
		if s, ok := plan[key].(string); ok && s != "" {
			protected = append(protected, s)
		}
	}
	for _, p := range protected {
		rp, err := primitives.ResolvePath(p, false)
		if err != nil {
			continue
		}
		if primitives.Overlaps(resolvedRoot, rp) {
			return fmt.Errorf("snapshot state %s overlaps %s; set XDG_STATE_HOME outside the project tree, its workspace and every home", resolvedRoot, p)
		}
	}
	return nil
}

func Planned(plan map[string]any, runID string) (string, string, error) {
	tree, _ := plan["tree"].(string)
	root := TreeDir(tree)
	if err := CheckLocation(root, plan); err != nil {
		return "", "", err
	}
	run := filepath.Join(root, runID)
	return run, filepath.Join(run, SnapshotDir, "workspace"), nil
}

func Create(plan map[string]any, agent string) (string, string, error) {
	if src, _ := plan["workspace_source"].(string); src != "snapshot" {
		return "", "", errors.New("the selected policy does not use workspace: snapshot")
	}
	wsPath, _ := plan["workspace"].(string)
	wdPath, _ := plan["workdir"].(string)
	tree, _ := plan["tree"].(string)
	variant, _ := plan["variant"].(string)
	rel, err := filepath.Rel(wsPath, wdPath)
	if err != nil || strings.HasPrefix(rel, "..") {
		return "", "", fmt.Errorf("workdir %s is not inside workspace %s", wdPath, wsPath)
	}
	var excl []string
	if rawExcl, ok := plan["workspace_exclude"].([]any); ok {
		for _, e := range rawExcl {
			if s, ok := e.(string); ok {
				excl = append(excl, s)
			}
		}
	}
	runID := NewRunID(variant)
	run, _, err := Planned(plan, runID)
	if err != nil {
		return "", "", err
	}
	parentRoot, err := primitives.Directory(filepath.Dir(run), true, true)
	if err != nil {
		return "", "", err
	}
	_ = parentRoot.Close()
	if err := os.Mkdir(run, 0700); err != nil {
		return "", "", err
	}
	cleanup := true
	defer func() {
		if cleanup {
			_ = Remove(run)
		}
	}()
	res, err := workspace.CreateSnapshot(wsPath, filepath.Join(run, SnapshotDir), excl)
	if err != nil {
		return "", "", err
	}
	guest := res["workspace_path"].(string)
	if rel != "." {
		sub, err := primitives.Directory(filepath.Join(guest, rel), true, false)
		if err != nil {
			return "", "", err
		}
		_ = sub.Close()
	}
	record := map[string]any{
		"schema":      1,
		"run_id":      runID,
		"tree":        tree,
		"workspace":   wsPath,
		"workdir":     wdPath,
		"variant":     variant,
		"agent":       agent,
		"snapshot_id": res["snapshot_id"],
		"created":     time.Now().UTC().Format("2006-01-02T15:04:05+00:00"),
	}
	encoded := []byte(jsonout.PythonASCII(record))
	if err := primitives.AtomicWrite(filepath.Join(run, RunFile), encoded, 0400, true); err != nil {
		return "", "", err
	}
	cleanup = false
	return runID, guest, nil
}

func LoadRun(tree, runID string) (string, map[string]any, error) {
	id, err := CheckRunID(runID)
	if err != nil {
		return "", nil, err
	}
	run := filepath.Join(TreeDir(tree), id)
	info, err := os.Lstat(run)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return "", nil, fmt.Errorf("no snapshot run %s for %s (see: silo snapshot list)", runID, tree)
	}
	r, err := primitives.Directory(run, false, true)
	if err != nil {
		return "", nil, err
	}
	_ = r.Close()
	data, _, err := primitives.ReadFile(filepath.Join(run, RunFile), MaxRunFile)
	if err != nil {
		return "", nil, err
	}
	var record map[string]any
	if err := json.Unmarshal(data, &record); err != nil {
		return "", nil, err
	}
	if schema, ok := record["schema"].(float64); !ok || int(schema) != 1 ||
		record["run_id"] != runID || record["tree"] != tree {
		return "", nil, fmt.Errorf("snapshot run %s does not belong to %s", runID, tree)
	}
	return run, record, nil
}

type RunSummary struct {
	Record map[string]any
	Status string
}

func Runs(tree string) ([]RunSummary, error) {
	root := TreeDir(tree)
	info, err := os.Lstat(root)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return nil, nil
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return nil, err
	}
	var names []string
	for _, e := range entries {
		if runIDPattern.MatchString(e.Name()) {
			names = append(names, e.Name())
		}
	}
	slices.Sort(names)
	var out []RunSummary
	for _, entry := range names {
		run, record, err := LoadRun(tree, entry)
		if err != nil {
			Warn(fmt.Sprintf("skipping %s: %v", filepath.Join(root, entry), err))
			continue
		}
		reportPath := filepath.Join(run, ReviewDir, "report.json")
		status := "not reviewed"
		if rInfo, err := os.Lstat(reportPath); err == nil && rInfo.Mode()&os.ModeSymlink == 0 && rInfo.Mode().IsRegular() {
			raw, _, err := primitives.ReadFile(reportPath, workspace.MaxFile)
			if err == nil {
				var rep map[string]any
				if json.Unmarshal(raw, &rep) == nil {
					proposed := 0
					if changes, ok := rep["changes"].([]any); ok {
						for _, ch := range changes {
							if m, ok := ch.(map[string]any); ok && m["disposition"] == "guest-change" {
								proposed++
							}
						}
					}
					conflicts := 0
					if cList, ok := rep["conflicts"].([]any); ok {
						conflicts = len(cList)
					}
					status = fmt.Sprintf("reviewed: %d proposed, %d conflicts", proposed, conflicts)
				}
			}
		}
		out = append(out, RunSummary{Record: record, Status: status})
	}
	return out, nil
}

func unlock(dirPath string) error {
	entries, err := os.ReadDir(dirPath)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.Type()&os.ModeSymlink != 0 {
			continue
		}
		if entry.IsDir() {
			sub := filepath.Join(dirPath, entry.Name())
			_ = os.Chmod(sub, 0700)
			_ = unlock(sub)
		}
	}
	return nil
}

func Remove(run string) error {
	info, err := os.Lstat(run)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return fmt.Errorf("%s is not a snapshot directory", run)
	}
	_ = unlock(run)
	return os.RemoveAll(run)
}

func withLock(tree, runID string, fn func(run string, record map[string]any) error) error {
	id, err := CheckRunID(runID)
	if err != nil {
		return err
	}
	run := filepath.Join(TreeDir(tree), id)
	fd, err := unix.Open(run, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		if errors.Is(err, unix.ENOENT) || errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.ELOOP) {
			return fmt.Errorf("no snapshot run %s for %s (see: silo snapshot list)", runID, tree)
		}
		return err
	}
	defer unix.Close(fd)
	if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		if errors.Is(err, unix.EWOULDBLOCK) {
			return fmt.Errorf("another silo snapshot review, diff or drop of %s is running", runID)
		}
		return err
	}
	curInfo, err := os.Lstat(run)
	if err != nil {
		return fmt.Errorf("no snapshot run %s for %s (see: silo snapshot list)", runID, tree)
	}
	var opened unix.Stat_t
	if err := unix.Fstat(fd, &opened); err != nil {
		return err
	}
	curSt := curInfo.Sys().(*syscall.Stat_t)
	if uint64(curSt.Dev) != uint64(opened.Dev) || uint64(curSt.Ino) != uint64(opened.Ino) {
		return fmt.Errorf("no snapshot run %s for %s (see: silo snapshot list)", runID, tree)
	}
	rPath, record, err := LoadRun(tree, runID)
	if err != nil {
		return err
	}
	return fn(rPath, record)
}

func recoverReview(run string) error {
	dest := filepath.Join(run, ReviewDir)
	retired := filepath.Join(run, RetiredDir)
	staging := filepath.Join(run, StagingDir)
	for _, p := range []string{dest, retired, staging} {
		if primitives.IsSymlink(p) {
			return fmt.Errorf("%s must not be a symlink", p)
		}
	}
	if _, err := os.Stat(retired); err == nil {
		if _, err := os.Stat(dest); err == nil {
			if err := Remove(retired); err != nil {
				return err
			}
		} else if err := os.Rename(retired, dest); err != nil {
			return err
		}
	}
	if _, err := os.Stat(staging); err == nil {
		if err := Remove(staging); err != nil {
			return err
		}
	}
	return nil
}

func Review(tree, runID string) (map[string]any, map[string]any, error) {
	var result, report map[string]any
	err := withLock(tree, runID, func(run string, record map[string]any) error {
		dest := filepath.Join(run, ReviewDir)
		retired := filepath.Join(run, RetiredDir)
		staging := filepath.Join(run, StagingDir)
		if err := recoverReview(run); err != nil {
			return err
		}
		snap := filepath.Join(run, SnapshotDir)
		wsPath, _ := record["workspace"].(string)
		if _, err := workspace.PrepareImport(snap, filepath.Join(snap, "workspace"), wsPath, staging); err != nil {
			return err
		}
		if _, err := os.Stat(dest); err == nil {
			if err := os.Rename(dest, retired); err != nil {
				return err
			}
		}
		if err := os.Rename(staging, dest); err != nil {
			return err
		}
		if _, err := os.Stat(retired); err == nil {
			if err := Remove(retired); err != nil {
				return err
			}
		}
		raw, _, err := primitives.ReadFile(filepath.Join(dest, "report.json"), workspace.MaxFile)
		if err != nil {
			return err
		}
		if err := json.Unmarshal(raw, &report); err != nil {
			return err
		}
		result = map[string]any{
			"review_path": filepath.Join(dest, "review"),
			"report_path": filepath.Join(dest, "report.json"),
			"conflicts":   report["conflicts"],
		}
		return nil
	})
	return result, report, err
}

func modeBytes(executable bool) string {
	if executable {
		return "100755"
	}
	return "100644"
}

func treeFile(root, name, digest string) (*workspace.FileValue, error) {
	rel, err := workspace.RelativePath(name)
	if err != nil {
		return nil, err
	}
	content, info, err := primitives.ReadFile(filepath.Join(root, filepath.FromSlash(rel)), workspace.MaxFile)
	if err != nil {
		return nil, err
	}
	sum := fmt.Sprintf("%x", sha256.Sum256(content))
	if sum != digest {
		return nil, fmt.Errorf("%s/%s no longer matches the review report; run: silo snapshot review again", root, name)
	}
	return &workspace.FileValue{
		Data:       content,
		Executable: info.Mode().Perm()&0111 != 0,
		SHA256:     sum,
	}, nil
}

func filePatch(name string, oldVal, newVal *workspace.FileValue) ([]byte, bool, error) {
	if (oldVal != nil && bytes.IndexByte(oldVal.Data, 0) >= 0) ||
		(newVal != nil && bytes.IndexByte(newVal.Data, 0) >= 0) {
		return nil, false, nil
	}
	var out bytes.Buffer
	fmt.Fprintf(&out, "diff --git a/%s b/%s\n", name, name)
	if oldVal == nil {
		fmt.Fprintf(&out, "new file mode %s\n", modeBytes(newVal.Executable))
	} else if newVal == nil {
		fmt.Fprintf(&out, "deleted file mode %s\n", modeBytes(oldVal.Executable))
	} else if oldVal.Executable != newVal.Executable {
		fmt.Fprintf(&out, "old mode %s\nnew mode %s\n", modeBytes(oldVal.Executable), modeBytes(newVal.Executable))
	}
	var before, after []byte
	if oldVal != nil {
		before = oldVal.Data
	}
	if newVal != nil {
		after = newVal.Data
	}
	if !bytes.Equal(before, after) {
		tmpDir, err := os.MkdirTemp("", "siloai-diff-")
		if err != nil {
			return nil, false, err
		}
		defer os.RemoveAll(tmpDir)
		oldFile := filepath.Join(tmpDir, "old")
		newFile := filepath.Join(tmpDir, "new")
		if err := os.WriteFile(oldFile, before, 0600); err != nil {
			return nil, false, err
		}
		if err := os.WriteFile(newFile, after, 0600); err != nil {
			return nil, false, err
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "git", "diff", "--no-index", "--no-ext-diff", "--no-color", "--", oldFile, newFile)
		var stdout bytes.Buffer
		cmd.Stdout = &stdout
		err = cmd.Run()
		if err != nil {
			var exitErr *exec.ExitError
			if !errors.As(err, &exitErr) || exitErr.ExitCode() != 1 {
				return nil, false, fmt.Errorf("git diff --no-index failed: %w", err)
			}
		}
		lines := bytes.SplitAfter(stdout.Bytes(), []byte("\n"))
		inHunks := false
		for _, line := range lines {
			if len(line) == 0 {
				continue
			}
			if !inHunks {
				if bytes.HasPrefix(line, []byte("--- ")) {
					if oldVal == nil {
						out.WriteString("--- /dev/null\n")
					} else {
						fmt.Fprintf(&out, "--- a/%s\n", name)
					}
					continue
				}
				if bytes.HasPrefix(line, []byte("+++ ")) {
					if newVal == nil {
						out.WriteString("+++ /dev/null\n")
					} else {
						fmt.Fprintf(&out, "+++ b/%s\n", name)
					}
					inHunks = true
					continue
				}
				continue
			}
			out.Write(line)
		}
	}
	return out.Bytes(), true, nil
}

func Diff(tree, runID string) ([]byte, []string, []string, error) {
	var patch []byte
	var binary, conflicts []string
	err := withLock(tree, runID, func(run string, record map[string]any) error {
		if err := recoverReview(run); err != nil {
			return err
		}
		reportPath := filepath.Join(run, ReviewDir, "report.json")
		rInfo, err := os.Lstat(reportPath)
		if err != nil || rInfo.Mode()&os.ModeSymlink != 0 || !rInfo.Mode().IsRegular() {
			return fmt.Errorf("snapshot run %s has no review yet; run: silo snapshot review %s", runID, runID)
		}
		raw, _, err := primitives.ReadFile(reportPath, workspace.MaxFile)
		if err != nil {
			return err
		}
		var report map[string]any
		if err := json.Unmarshal(raw, &report); err != nil {
			return err
		}
		manifest, _, err := workspace.LoadSnapshot(filepath.Join(run, SnapshotDir))
		if err != nil {
			return err
		}
		if manifest["snapshot_id"] != report["snapshot_id"] {
			return errors.New("review report belongs to another snapshot; run: silo snapshot review again")
		}
		var patterns []string
		if rawExcl, ok := manifest["exclude"].([]any); ok {
			for _, e := range rawExcl {
				if s, ok := e.(string); ok {
					patterns = append(patterns, s)
				}
			}
		}
		wsPath, _ := record["workspace"].(string)
		current, _, err := workspace.StableTree(wsPath, patterns, false)
		if err != nil {
			return err
		}
		curDigest := fmt.Sprintf("%x", sha256.Sum256([]byte(jsonout.PythonASCII(workspace.Descriptors(current)))))
		if curDigest != report["current_tree_digest"] {
			return fmt.Errorf("the live project changed since the review; run: silo snapshot review %s", runID)
		}
		var patchBuf bytes.Buffer
		if rawChanges, ok := report["changes"].([]any); ok {
			for _, chRaw := range rawChanges {
				ch, _ := chRaw.(map[string]any)
				if ch["disposition"] != "guest-change" {
					continue
				}
				if ch["current"] != ch["baseline"] {
					continue
				}
				name, _ := ch["path"].(string)
				var oldVal, newVal *workspace.FileValue
				if bSha, ok := ch["baseline"].(string); ok && bSha != "" {
					oldVal, err = treeFile(filepath.Join(run, SnapshotDir, "baseline"), name, bSha)
					if err != nil {
						return err
					}
				}
				if gSha, ok := ch["guest"].(string); ok && gSha != "" {
					newVal, err = treeFile(filepath.Join(run, ReviewDir, "review"), name, gSha)
					if err != nil {
						return err
					}
				}
				piece, ok, err := filePatch(name, oldVal, newVal)
				if err != nil {
					return err
				}
				if !ok {
					binary = append(binary, name)
				} else {
					patchBuf.Write(piece)
				}
			}
		}
		patch = patchBuf.Bytes()
		if rawConf, ok := report["conflicts"].([]any); ok {
			for _, c := range rawConf {
				if s, ok := c.(string); ok {
					conflicts = append(conflicts, s)
				}
			}
		}
		return nil
	})
	return patch, binary, conflicts, err
}

func Drop(tree, runID string) (string, error) {
	var removed string
	err := withLock(tree, runID, func(run string, _ map[string]any) error {
		if err := Remove(run); err != nil {
			return err
		}
		removed = run
		return nil
	})
	return removed, err
}

func CurrentTree(start string) (string, error) {
	tree, err := projecthome.FindTree(start)
	if err != nil {
		return "", err
	}
	if tree == "" {
		abs, _ := primitives.ResolvePath(start, false)
		return "", fmt.Errorf("no .silo/silo.yaml or registered project found at or above %s", abs)
	}
	return tree, nil
}
