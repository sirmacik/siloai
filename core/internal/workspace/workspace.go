package workspace

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"siloai/core/internal/jsonout"
	"siloai/core/internal/primitives"
)

const (
	MaxFile    = 16 * 1024 * 1024
	MaxTotal   = 256 * 1024 * 1024
	MaxEntries = 10000
)

var (
	ExcludedNames = map[string]bool{
		".git": true, ".hg": true, ".svn": true, ".ssh": true, ".aws": true, ".azure": true, ".gnupg": true,
		".config": true, ".local": true, ".cache": true, ".claude": true, ".codex": true, ".vscode": true,
		".idea": true, ".envrc": true, ".dir-locals.el": true, ".gitconfig": true, ".gitattributes": true,
		".gitmodules": true, ".npmrc": true, ".pypirc": true, ".yarnrc": true, ".yarnrc.yml": true,
		".mcp.json": true, "mcp.json": true, "keys.json": true, "auth.json": true, "credentials.json": true,
		".credentials.json": true, "AGENTS.md": true, "CLAUDE.md": true, ".DS_Store": true, ".gemini": true,
		".antigravity": true, ".antigravitycli": true, ".vibe": true, ".pi": true, ".serena": true,
		".claude-mem": true, ".npm": true, ".tokenjuice": true, ".mozilla": true, "google-chrome": true,
		"chromium": true, "BraveSoftware": true,
	}
	ExcludedPatterns = []string{".env*", "*.pem", "*.key", "*.p12", "*.pfx", "id_rsa*", "id_ed25519*"}
)

func RelativePath(value string) (string, error) {
	if len(value) > 4096 || !primitives.NormalizedRelative(value) || value == "." || value == ".." {
		return "", errors.New("workspace path must be normalized and relative")
	}
	for i := 0; i < len(value); i++ {
		c := value[i]
		if c < 32 || c == 127 || c == ':' || c == '\\' {
			return "", errors.New("workspace path contains unsupported characters")
		}
	}
	return value, nil
}

func Excluded(value string, patterns []string) bool {
	for _, part := range strings.Split(value, "/") {
		if ExcludedNames[part] {
			return true
		}
		for _, pat := range ExcludedPatterns {
			if primitives.MatchCase(pat, part) {
				return true
			}
		}
	}
	for _, pat := range patterns {
		if primitives.MatchCase(pat, value) {
			return true
		}
	}
	return false
}

func ValidatePatterns(patterns []string) ([]string, error) {
	if len(patterns) > 100 {
		return nil, errors.New("invalid workspace exclusion list")
	}
	for _, pat := range patterns {
		if pat == "" || len(pat) > 512 {
			return nil, errors.New("invalid workspace exclusion pattern")
		}
		for i := 0; i < len(pat); i++ {
			if pat[i] < 32 {
				return nil, errors.New("invalid workspace exclusion pattern")
			}
		}
	}
	if patterns == nil {
		return []string{}, nil
	}
	return append([]string(nil), patterns...), nil
}

type FileValue struct {
	Data       []byte
	Executable bool
	SHA256     string
}

func makeFileValue(data []byte, mode os.FileMode) FileValue {
	sum := sha256.Sum256(data)
	return FileValue{
		Data:       data,
		Executable: mode&0111 != 0,
		SHA256:     fmt.Sprintf("%x", sum),
	}
}

func FileValueEqual(a, b *FileValue) bool {
	if a == nil || b == nil {
		return a == b
	}
	return a.SHA256 == b.SHA256 && a.Executable == b.Executable
}

type fileSig struct {
	dev     uint64
	ino     uint64
	mode    uint32
	nlink   uint64
	size    int64
	mtimeNs int64
	ctimeNs int64
}

func signature(info os.FileInfo) fileSig {
	st := info.Sys().(*syscall.Stat_t)
	return fileSig{
		dev:     uint64(st.Dev),
		ino:     uint64(st.Ino),
		mode:    uint32(st.Mode),
		nlink:   uint64(st.Nlink),
		size:    int64(st.Size),
		mtimeNs: info.ModTime().UnixNano(),
	}
}

func ScanTree(rootPath string, patterns []string, rejectExcluded bool) (map[string]FileValue, map[string]fileSig, []string, error) {
	top, err := primitives.Directory(rootPath, false, false)
	if err != nil {
		return nil, nil, nil, err
	}
	defer top.Close()

	files := map[string]FileValue{}
	identities := map[string]fileSig{}
	var omitted []string
	total := 0
	count := 0

	var walk func(dir *os.Root, prefix string) error
	walk = func(dir *os.Root, prefix string) error {
		dotInfo, err := dir.Lstat(".")
		if err != nil {
			return err
		}
		before := signature(dotInfo)
		f, err := dir.Open(".")
		if err != nil {
			return err
		}
		entries, err := f.ReadDir(-1)
		_ = f.Close()
		if err != nil {
			return err
		}
		for _, entry := range entries {
			count++
			if count > MaxEntries {
				return errors.New("workspace entry limit exceeded")
			}
			ename := entry.Name()
			name := prefix + ename
			if _, err := RelativePath(name); err != nil {
				return err
			}
			if prefix != "" && ename == ".git" {
				return errors.New("nested Git repositories require explicit exclusion")
			}
			if Excluded(name, patterns) {
				if rejectExcluded {
					return errors.New("guest output contains protected configuration or secret path")
				}
				omitted = append(omitted, name)
				continue
			}
			info, err := dir.Lstat(ename)
			if err != nil {
				return err
			}
			if info.Mode()&(os.ModeSetuid|os.ModeSetgid) != 0 {
				return errors.New("workspace rejects setuid/setgid metadata")
			}
			if info.Mode()&os.ModeSymlink != 0 {
				return errors.New("workspace rejects links, sockets, pipes and devices")
			}
			if info.IsDir() {
				sub, err := dir.OpenRoot(ename)
				if err != nil {
					return err
				}
				subInfo, statErr := sub.Lstat(".")
				if statErr != nil || signature(subInfo) != signature(info) {
					_ = sub.Close()
					return errors.New("workspace changed during traversal")
				}
				err = walk(sub, name+"/")
				_ = sub.Close()
				if err != nil {
					return err
				}
				continue
			}
			if info.Mode().IsRegular() {
				file, opened, err := primitives.OpenRegular(dir, ename, os.O_RDONLY)
				if err != nil {
					return err
				}
				if signature(opened) != signature(info) {
					_ = file.Close()
					return errors.New("workspace file changed or has hard links")
				}
				if opened.Size() > MaxFile {
					_ = file.Close()
					return errors.New("workspace file size limit exceeded")
				}
				data := make([]byte, MaxFile+1)
				n, readErr := io.ReadFull(file, data)
				afterInfo, afterErr := file.Stat()
				_ = file.Close()
				if (readErr != nil && !errors.Is(readErr, io.EOF) && !errors.Is(readErr, io.ErrUnexpectedEOF)) ||
					n > MaxFile || afterErr != nil || signature(afterInfo) != signature(opened) {
					return errors.New("workspace file changed during read")
				}
				data = data[:n]
				total += len(data)
				if total > MaxTotal {
					return errors.New("workspace total size limit exceeded")
				}
				files[name] = makeFileValue(data, opened.Mode())
				identities[name] = signature(opened)
				continue
			}
			return errors.New("workspace rejects links, sockets, pipes and devices")
		}
		afterDot, err := dir.Lstat(".")
		if err != nil || signature(afterDot) != before {
			return errors.New("workspace directory changed during traversal")
		}
		key := strings.TrimSuffix(prefix, "/")
		if key == "" {
			key = "."
		}
		identities[key] = before
		return nil
	}

	if err := walk(top, ""); err != nil {
		return nil, nil, nil, err
	}
	slices.Sort(omitted)
	if omitted == nil {
		omitted = []string{}
	}
	return files, identities, omitted, nil
}

func treesEqual(f1, f2 map[string]FileValue, id1, id2 map[string]fileSig, om1, om2 []string) bool {
	if len(f1) != len(f2) || len(id1) != len(id2) || !slices.Equal(om1, om2) {
		return false
	}
	for k, v1 := range f1 {
		v2, ok := f2[k]
		if !ok || v1.SHA256 != v2.SHA256 || v1.Executable != v2.Executable {
			return false
		}
	}
	for k, s1 := range id1 {
		if s2, ok := id2[k]; !ok || s1 != s2 {
			return false
		}
	}
	return true
}

func StableTree(rootPath string, patterns []string, rejectExcluded bool) (map[string]FileValue, []string, error) {
	f1, id1, om1, err := ScanTree(rootPath, patterns, rejectExcluded)
	if err != nil {
		return nil, nil, err
	}
	f2, id2, om2, err := ScanTree(rootPath, patterns, rejectExcluded)
	if err != nil {
		return nil, nil, err
	}
	if !treesEqual(f1, f2, id1, id2, om1, om2) {
		return nil, nil, errors.New("workspace changed during snapshot; retry after edits stop")
	}
	return f1, om1, nil
}

func gitCommand(project string, allowMissing bool, limit int, args ...string) ([]byte, bool, error) {
	tmpHome, err := os.MkdirTemp("", "siloai-workspace-git-")
	if err != nil {
		return nil, false, err
	}
	defer os.RemoveAll(tmpHome)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmdArgs := append([]string{
		"--no-optional-locks", "--no-lazy-fetch",
		"-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
		"-c", "core.untrackedCache=false", "-C", project,
	}, args...)
	cmd := exec.CommandContext(ctx, "git", cmdArgs...)
	cmd.Env = []string{
		"HOME=" + tmpHome,
		"PATH=/usr/bin:/bin:/run/current-system/sw/bin",
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_TERMINAL_PROMPT=0",
		"LC_ALL=C",
	}
	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	err = cmd.Run()
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) && exitErr.ExitCode() == 1 && allowMissing {
			return nil, false, nil
		}
		return nil, false, errors.New("cannot read local Git index/objects without helpers or fetch")
	}
	if stdout.Len() > limit {
		return nil, false, errors.New("Git metadata exceeds workspace limit")
	}
	return stdout.Bytes(), true, nil
}

type indexEntry struct {
	ObjectID string `json:"object_id"`
	Mode     string `json:"mode"`
}

type headEntry struct {
	ObjectID string `json:"object_id"`
	Mode     string `json:"mode"`
	Kind     string `json:"kind"`
}

func StagedFiles(project string, patterns []string) (map[string]any, map[string]FileValue, map[string]any, error) {
	marker := filepath.Join(project, ".git")
	linfo, err := os.Lstat(marker)
	if os.IsNotExist(err) {
		return map[string]any{}, map[string]FileValue{}, map[string]any{}, nil
	}
	if err != nil {
		return nil, nil, nil, err
	}
	if linfo.Mode()&os.ModeSymlink != 0 {
		return nil, nil, nil, errors.New("Git metadata root must not be a symbolic link")
	}
	listing, _, err := gitCommand(project, false, MaxFile, "ls-files", "--stage", "-z")
	if err != nil {
		return nil, nil, nil, err
	}
	entries := map[string]any{}
	files := map[string]FileValue{}
	total := 0
	for _, row := range bytes.Split(listing, []byte{0}) {
		if len(row) == 0 {
			continue
		}
		tab := bytes.IndexByte(row, '\t')
		if tab < 0 {
			return nil, nil, nil, errors.New("invalid Git index entry")
		}
		fields := strings.Fields(string(row[:tab]))
		if len(fields) != 3 {
			return nil, nil, nil, errors.New("invalid Git index entry")
		}
		mode, oid, stage := fields[0], fields[1], fields[2]
		name := string(row[tab+1:])
		if _, err := RelativePath(name); err != nil {
			return nil, nil, nil, err
		}
		if Excluded(name, patterns) {
			continue
		}
		if stage != "0" {
			return nil, nil, nil, errors.New("resolve existing index merge conflicts before snapshot")
		}
		if mode != "100644" && mode != "100755" {
			return nil, nil, nil, errors.New("selected index contains symlink or submodule; exclude it explicitly")
		}
		if _, dup := entries[name]; dup || len(entries) >= MaxEntries {
			return nil, nil, nil, errors.New("invalid or oversized Git index")
		}
		sizeBytes, _, err := gitCommand(project, false, 100, "cat-file", "-s", oid)
		if err != nil {
			return nil, nil, nil, err
		}
		size, err := strconv.Atoi(strings.TrimSpace(string(sizeBytes)))
		if err != nil || size > MaxFile || total+size > MaxTotal {
			return nil, nil, nil, errors.New("staged file content exceeds workspace limits")
		}
		content, _, err := gitCommand(project, false, MaxFile, "cat-file", "blob", oid)
		if err != nil || len(content) != size {
			return nil, nil, nil, errors.New("Git object changed while reading")
		}
		mVal, _ := strconv.ParseUint(mode, 8, 32)
		entries[name] = map[string]any{"object_id": oid, "mode": mode}
		files[name] = makeFileValue(content, os.FileMode(mVal))
		total += size
	}
	recheck, _, err := gitCommand(project, false, MaxFile, "ls-files", "--stage", "-z")
	if err != nil || !bytes.Equal(recheck, listing) {
		return nil, nil, nil, errors.New("Git index changed during snapshot")
	}
	head := map[string]any{}
	headIDBytes, hasHead, err := gitCommand(project, true, 100, "rev-parse", "--verify", "-q", "HEAD")
	if err != nil {
		return nil, nil, nil, err
	}
	if hasHead {
		headID := strings.TrimSpace(string(headIDBytes))
		treeList, _, err := gitCommand(project, false, MaxFile, "ls-tree", "-r", "-z", "--full-tree", headID)
		if err != nil {
			return nil, nil, nil, err
		}
		for _, row := range bytes.Split(treeList, []byte{0}) {
			if len(row) == 0 {
				continue
			}
			tab := bytes.IndexByte(row, '\t')
			if tab < 0 {
				continue
			}
			fields := strings.Fields(string(row[:tab]))
			if len(fields) != 3 {
				continue
			}
			mode, kind, oid := fields[0], fields[1], fields[2]
			name := string(row[tab+1:])
			if _, err := RelativePath(name); err != nil {
				return nil, nil, nil, err
			}
			if Excluded(name, patterns) {
				continue
			}
			if len(head) >= MaxEntries {
				return nil, nil, nil, errors.New("HEAD metadata exceeds workspace entry limit")
			}
			head[name] = map[string]any{"object_id": oid, "mode": mode, "kind": kind}
		}
		headRecheck, _, err := gitCommand(project, true, 100, "rev-parse", "--verify", "-q", "HEAD")
		if err != nil || strings.TrimSpace(string(headRecheck)) != headID {
			return nil, nil, nil, errors.New("Git HEAD changed during snapshot")
		}
	}
	return entries, files, head, nil
}

func Descriptors(files map[string]FileValue) map[string]any {
	out := make(map[string]any, len(files))
	for name, item := range files {
		out[name] = map[string]any{
			"sha256":     item.SHA256,
			"size":       len(item.Data),
			"executable": item.Executable,
		}
	}
	return out
}

func ensureSeparate(destination string, roots ...string) (string, error) {
	absDest, err := primitives.Absolute(destination)
	if err != nil {
		return "", err
	}
	parentRoot, err := primitives.Directory(filepath.Dir(absDest), false, true)
	if err != nil {
		return "", err
	}
	_ = parentRoot.Close()
	parent, err := primitives.ResolvePath(filepath.Dir(absDest), true)
	if err != nil {
		return "", err
	}
	resolved := filepath.Join(parent, filepath.Base(absDest))
	for _, r := range roots {
		rr, err := primitives.ResolvePath(r, true)
		if err != nil {
			return "", err
		}
		if primitives.Overlaps(rr, resolved) {
			return "", errors.New("snapshot/import paths must not overlap protected inputs")
		}
	}
	if _, err := os.Lstat(absDest); err == nil || !os.IsNotExist(err) {
		return "", errors.New("snapshot/import destination must be new")
	}
	return absDest, nil
}

func WriteTree(rootPath string, files map[string]FileValue, readonly bool) error {
	r, err := primitives.Directory(rootPath, true, true)
	if err != nil {
		return err
	}
	_ = r.Close()
	names := make([]string, 0, len(files))
	for name := range files {
		names = append(names, name)
	}
	slices.Sort(names)
	for _, name := range names {
		rel, err := RelativePath(name)
		if err != nil {
			return err
		}
		item := files[name]
		mode := os.FileMode(0600)
		if readonly {
			mode = 0400
		}
		if item.Executable {
			mode |= 0100
		}
		if err := primitives.AtomicWrite(filepath.Join(rootPath, filepath.FromSlash(rel)), item.Data, mode, true); err != nil {
			return err
		}
	}
	return nil
}

func CreateSnapshot(project, destination string, exclude []string) (map[string]any, error) {
	absProj, err := primitives.Absolute(project)
	if err != nil {
		return nil, err
	}
	pRoot, err := primitives.Directory(absProj, false, false)
	if err != nil {
		return nil, err
	}
	_ = pRoot.Close()
	patterns, err := ValidatePatterns(exclude)
	if err != nil {
		return nil, err
	}
	dest, err := ensureSeparate(destination, absProj)
	if err != nil {
		return nil, err
	}
	working, omitted, err := StableTree(absProj, patterns, false)
	if err != nil {
		return nil, err
	}
	index, staged, head, err := StagedFiles(absProj, patterns)
	if err != nil {
		return nil, err
	}
	again, _, err := StableTree(absProj, patterns, false)
	if err != nil {
		return nil, err
	}
	if !treesEqual(again, working, nil, nil, nil, nil) {
		return nil, errors.New("working tree changed while index was captured")
	}
	resolvedProj, err := primitives.ResolvePath(absProj, true)
	if err != nil {
		return nil, err
	}
	records := map[string]any{}
	for name, item := range working {
		st, inStaged := staged[name]
		_, tracked := index[name]
		records[name] = map[string]any{
			"sha256":     item.SHA256,
			"size":       len(item.Data),
			"executable": item.Executable,
			"tracked":    tracked,
			"unstaged":   !inStaged || !FileValueEqual(&item, &st),
		}
	}
	stagedChanges := map[string]any{}
	allKeys := map[string]bool{}
	for k := range head {
		allKeys[k] = true
	}
	for k := range index {
		allKeys[k] = true
	}
	for name := range allKeys {
		hRaw, inH := head[name]
		idxRaw, inI := index[name]
		if !inI {
			stagedChanges[name] = "deleted"
		} else if !inH {
			stagedChanges[name] = "added"
		} else {
			h := hRaw.(map[string]any)
			idx := idxRaw.(map[string]any)
			if h["object_id"] != idx["object_id"] || h["mode"] != idx["mode"] {
				stagedChanges[name] = "modified"
			}
		}
	}
	deletedTracked := []string{}
	for name := range index {
		if _, ok := working[name]; !ok {
			deletedTracked = append(deletedTracked, name)
		}
	}
	slices.Sort(deletedTracked)
	manifest := map[string]any{
		"schema":          1,
		"project":         resolvedProj,
		"exclude":         patterns,
		"omitted":         omitted,
		"files":           records,
		"index":           index,
		"staged":          Descriptors(staged),
		"head":            head,
		"staged_changes":  stagedChanges,
		"deleted_tracked": deletedTracked,
	}
	canon := jsonout.PythonASCII(manifest)
	sum := sha256.Sum256([]byte(canon))
	snapshotID := fmt.Sprintf("%x", sum)
	manifest["snapshot_id"] = snapshotID
	encoded := []byte(jsonout.PythonASCII(manifest))
	if len(encoded) > MaxFile {
		return nil, errors.New("snapshot metadata exceeds size limit")
	}
	if err := os.Mkdir(dest, 0700); err != nil {
		return nil, err
	}
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.RemoveAll(dest)
		}
	}()
	if err := WriteTree(filepath.Join(dest, "baseline"), working, true); err != nil {
		return nil, err
	}
	if err := WriteTree(filepath.Join(dest, "workspace"), working, false); err != nil {
		return nil, err
	}
	if err := WriteTree(filepath.Join(dest, "staged"), staged, true); err != nil {
		return nil, err
	}
	if err := primitives.AtomicWrite(filepath.Join(dest, "manifest.json"), encoded, 0400, true); err != nil {
		return nil, err
	}
	cleanup = false
	return map[string]any{
		"schema":         1,
		"snapshot_id":    snapshotID,
		"baseline_path":  filepath.Join(dest, "baseline"),
		"workspace_path": filepath.Join(dest, "workspace"),
		"manifest_path":  filepath.Join(dest, "manifest.json"),
	}, nil
}

func archiveFiles(archivePath string, patterns []string) (map[string]FileValue, error) {
	raw, _, err := primitives.ReadFile(archivePath, MaxTotal)
	if err != nil {
		return nil, err
	}
	if len(raw) >= 2 && raw[0] == 0x1f && raw[1] == 0x8b {
		gz, err := gzip.NewReader(bytes.NewReader(raw))
		if err != nil {
			return nil, err
		}
		limit := int64(MaxTotal + MaxEntries*1024)
		expanded, err := io.ReadAll(io.LimitReader(gz, limit+1))
		_ = gz.Close()
		if err != nil {
			return nil, err
		}
		if int64(len(expanded)) > limit {
			return nil, errors.New("compressed archive exceeds expansion limit")
		}
		raw = expanded
	}
	files := map[string]FileValue{}
	seen := map[string]bool{}
	total := 0
	tr := tar.NewReader(bytes.NewReader(raw))
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, err
		}
		name := hdr.Name
		if hdr.Typeflag == tar.TypeDir {
			name = strings.TrimSuffix(name, "/")
		}
		if _, err := RelativePath(name); err != nil {
			return nil, err
		}
		if seen[name] || len(seen) >= MaxEntries {
			return nil, errors.New("archive contains duplicate paths or too many entries")
		}
		seen[name] = true
		if Excluded(name, patterns) {
			return nil, errors.New("guest archive contains protected configuration or secret path")
		}
		if hdr.Mode&06000 != 0 || len(hdr.PAXRecords) > 0 || hdr.Typeflag == tar.TypeGNUSparse {
			return nil, errors.New("archive contains unsafe metadata")
		}
		if hdr.Typeflag == tar.TypeDir {
			continue
		}
		if (hdr.Typeflag != tar.TypeReg && hdr.Typeflag != tar.TypeRegA) || hdr.Size > MaxFile || hdr.Size < 0 {
			return nil, errors.New("archive contains links, special files or oversized content")
		}
		total += int(hdr.Size)
		if total > MaxTotal {
			return nil, errors.New("archive expands beyond workspace size limit")
		}
		content, err := io.ReadAll(io.LimitReader(tr, MaxFile+1))
		if err != nil || int64(len(content)) != hdr.Size {
			return nil, errors.New("archive content size mismatch")
		}
		files[name] = makeFileValue(content, os.FileMode(hdr.Mode))
	}
	for name := range seen {
		cur := path.Dir(name)
		for cur != "." && cur != "/" {
			if _, ok := files[cur]; ok {
				return nil, errors.New("archive file/directory paths overlap")
			}
			cur = path.Dir(cur)
		}
	}
	return files, nil
}

func LoadSnapshot(snapPath string) (map[string]any, map[string]FileValue, error) {
	absSnap, err := primitives.Absolute(snapPath)
	if err != nil {
		return nil, nil, err
	}
	r, err := primitives.Directory(absSnap, false, true)
	if err != nil {
		return nil, nil, err
	}
	_ = r.Close()
	manifestFile := filepath.Join(absSnap, "manifest.json")
	content, info, err := primitives.ReadFile(manifestFile, MaxFile)
	if err != nil {
		return nil, nil, err
	}
	if !primitives.Owned(info) || info.Mode().Perm()&0022 != 0 {
		return nil, nil, errors.New("snapshot manifest is not private host-owned metadata")
	}
	var manifest map[string]any
	if err := json.Unmarshal(content, &manifest); err != nil {
		return nil, nil, err
	}
	snapID, _ := manifest["snapshot_id"].(string)
	delete(manifest, "snapshot_id")
	// Check both PythonASCII and compact json in case manifest was written by either.
	sum := sha256.Sum256([]byte(jsonout.PythonASCII(manifest)))
	if fmt.Sprintf("%x", sum) != snapID {
		return nil, nil, errors.New("snapshot manifest digest mismatch")
	}
	if schema, ok := manifest["schema"].(float64); !ok || int(schema) != 1 {
		return nil, nil, errors.New("unsupported workspace manifest")
	}
	rawExcl, _ := manifest["exclude"].([]any)
	patterns := make([]string, 0, len(rawExcl))
	for _, e := range rawExcl {
		s, ok := e.(string)
		if !ok {
			return nil, nil, errors.New("invalid workspace exclusion pattern")
		}
		patterns = append(patterns, s)
	}
	if _, err := ValidatePatterns(patterns); err != nil {
		return nil, nil, err
	}
	baseline, _, err := StableTree(filepath.Join(absSnap, "baseline"), patterns, true)
	if err != nil {
		return nil, nil, err
	}
	rawFiles, _ := manifest["files"].(map[string]any)
	if len(baseline) != len(rawFiles) {
		return nil, nil, errors.New("snapshot baseline was modified")
	}
	for name, item := range baseline {
		rf, ok := rawFiles[name].(map[string]any)
		if !ok {
			return nil, nil, errors.New("snapshot baseline was modified")
		}
		rSha, _ := rf["sha256"].(string)
		rSize, _ := rf["size"].(float64)
		rExec, _ := rf["executable"].(bool)
		if rSha != item.SHA256 || int(rSize) != len(item.Data) || rExec != item.Executable {
			return nil, nil, errors.New("snapshot baseline was modified")
		}
	}
	manifest["snapshot_id"] = snapID
	return manifest, baseline, nil
}

func PrepareImport(snapshot, guestTree, currentProject, destination string) (map[string]any, error) {
	absSnap, err := primitives.Absolute(snapshot)
	if err != nil {
		return nil, err
	}
	absGuest, err := primitives.Absolute(guestTree)
	if err != nil {
		return nil, err
	}
	absProj, err := primitives.Absolute(currentProject)
	if err != nil {
		return nil, err
	}
	manifest, baseline, err := LoadSnapshot(absSnap)
	if err != nil {
		return nil, err
	}
	resolvedProj, err := primitives.ResolvePath(absProj, true)
	if err != nil {
		return nil, err
	}
	if resolvedProj != manifest["project"].(string) {
		return nil, errors.New("import project does not match snapshot origin")
	}
	dest, err := ensureSeparate(destination, absSnap, absGuest, absProj)
	if err != nil {
		return nil, err
	}
	var patterns []string
	for _, e := range manifest["exclude"].([]any) {
		patterns = append(patterns, e.(string))
	}
	var guest map[string]FileValue
	gInfo, err := os.Lstat(absGuest)
	if err == nil && gInfo.Mode()&os.ModeSymlink == 0 && gInfo.IsDir() {
		guest, _, err = StableTree(absGuest, patterns, true)
	} else {
		guest, err = archiveFiles(absGuest, patterns)
	}
	if err != nil {
		return nil, err
	}
	current, _, err := StableTree(absProj, patterns, false)
	if err != nil {
		return nil, err
	}
	allNamesMap := map[string]bool{}
	for k := range baseline {
		allNamesMap[k] = true
	}
	for k := range guest {
		allNamesMap[k] = true
	}
	for k := range current {
		allNamesMap[k] = true
	}
	allNames := make([]string, 0, len(allNamesMap))
	for k := range allNamesMap {
		allNames = append(allNames, k)
	}
	slices.Sort(allNames)

	merged := map[string]FileValue{}
	candidates := map[string]FileValue{}
	conflicts := []string{}
	changes := []map[string]any{}

	ptr := func(m map[string]FileValue, k string) *FileValue {
		if v, ok := m[k]; ok {
			return &v
		}
		return nil
	}
	shaOrNil := func(v *FileValue) any {
		if v == nil {
			return nil
		}
		return v.SHA256
	}

	for _, name := range allNames {
		before := ptr(baseline, name)
		after := ptr(guest, name)
		now := ptr(current, name)
		var chosen *FileValue
		var disp string
		if FileValueEqual(after, before) {
			chosen, disp = now, "host-preserved"
		} else if FileValueEqual(now, before) || FileValueEqual(after, now) {
			chosen, disp = after, "guest-change"
		} else {
			chosen, disp = now, "conflict"
			conflicts = append(conflicts, name)
			if after != nil {
				candidates[name] = *after
			}
		}
		if chosen != nil {
			merged[name] = *chosen
		}
		if !FileValueEqual(after, before) || !FileValueEqual(now, before) {
			changes = append(changes, map[string]any{
				"path":        name,
				"disposition": disp,
				"baseline":    shaOrNil(before),
				"guest":       shaOrNil(after),
				"current":     shaOrNil(now),
			})
		}
	}
	collisions := map[string]bool{}
	for name := range merged {
		for parent := path.Dir(name); parent != "."; parent = path.Dir(parent) {
			if _, exists := merged[parent]; exists {
				collisions[parent] = true
			}
		}
	}
	affected := func(name string) bool {
		for parent := name; parent != "."; parent = path.Dir(parent) {
			if collisions[parent] {
				return true
			}
		}
		return false
	}
	for _, name := range allNames {
		if !affected(name) {
			continue
		}
		if value, ok := current[name]; ok {
			merged[name] = value
		} else {
			delete(merged, name)
		}
		if value, ok := guest[name]; ok {
			candidates[name] = value
		}
		conflicts = append(conflicts, name)
	}
	for _, change := range changes {
		if affected(change["path"].(string)) {
			change["disposition"] = "conflict"
		}
	}
	slices.Sort(conflicts)
	conflicts = slices.Compact(conflicts)
	curSum := sha256.Sum256([]byte(jsonout.PythonASCII(Descriptors(current))))
	report := map[string]any{
		"schema":                1,
		"snapshot_id":           manifest["snapshot_id"],
		"conflicts":             conflicts,
		"changes":               changes,
		"live_project_modified": false,
		"current_tree_digest":   fmt.Sprintf("%x", curSum),
	}
	encodedReport := []byte(jsonout.PythonASCII(report))
	if len(encodedReport) > MaxFile {
		return nil, errors.New("review report exceeds size limit")
	}
	if err := os.Mkdir(dest, 0700); err != nil {
		return nil, err
	}
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.RemoveAll(dest)
		}
	}()
	if err := WriteTree(filepath.Join(dest, "review"), merged, false); err != nil {
		return nil, err
	}
	if err := WriteTree(filepath.Join(dest, "guest-conflicts"), candidates, false); err != nil {
		return nil, err
	}
	if err := primitives.AtomicWrite(filepath.Join(dest, "report.json"), encodedReport, 0400, true); err != nil {
		return nil, err
	}
	cleanup = false
	return map[string]any{
		"schema":      1,
		"review_path": filepath.Join(dest, "review"),
		"report_path": filepath.Join(dest, "report.json"),
		"conflicts":   conflicts,
	}, nil
}
