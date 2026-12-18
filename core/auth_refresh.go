package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"

	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

const (
	refreshClaudeCredentials = ".claude/.credentials.json"
	refreshClaudeState       = ".claude.json"
	refreshCodexAuth         = ".codex/auth.json"
	refreshQueryTimeout      = 20 * time.Second
	refreshMaxExpiryMS       = 253402300799000
	refreshWarning           = "WARNING: after a refresh the host and this silo share one OAuth refresh token; the first side to refresh\n" +
		"  logs the other out. For a long-lived silo log in separately inside it (docs/project-homes-runbook.md).\n" +
		"  The replaced files stay beside the new ones as <name>.bak-<timestamp>; delete them when no longer needed.\n"
)

// WHY: the reasons name why a login has no host file to copy; the commands are those of project-homes-runbook.md.
var refreshNotRefreshable = [][3]string{
	{"pi", "provider logins are never copied by refresh", "silo pi, then /login"},
	{"gh", "the host login lives in the system keyring, not in a file", "silo s, then gh auth login"},
	{"agy", "no host token file; the silo keeps its own self-refreshing token", "silo s, then agy"},
	{"llm", "API keys are never copied by refresh", "silo s, then llm keys set <name>"},
	{"vibe", "its API key file is never copied by refresh", "set MISTRAL_API_KEY through data_env, or run vibe (silo v)"},
}

var refreshTimestamp = regexp.MustCompile(`^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})$`)
var refreshInteger = regexp.MustCompile(`^-?\d+$`)

type refreshContent struct {
	present bool
	data    []byte
}

func (c refreshContent) equal(other refreshContent) bool {
	return c.present == other.present && bytes.Equal(c.data, other.data)
}

type refreshAction struct {
	agent, rel, kind, reason string
	content                  []byte
	current                  refreshContent
}

type refreshGroup struct {
	target         authSilo
	agents, status []string
	actions        []refreshAction
	tighten        []string
	sessions       []string
	unknown        []string
}

func (g *refreshGroup) writes() []refreshAction {
	var out []refreshAction
	for _, a := range g.actions {
		if a.content != nil {
			out = append(out, a)
		}
	}
	return out
}

type refreshOptions struct {
	target, identity, variant string
	agents                    []string
	dryRun, yes, force        bool
}

func parseRefreshOptions(args []string) (refreshOptions, error) {
	o := refreshOptions{target: "."}
	var positionals []string
	for len(args) != 0 {
		arg := args[0]
		args = args[1:]
		if arg == "--" {
			positionals = append(positionals, args...)
			break
		}
		if !strings.HasPrefix(arg, "-") {
			positionals = append(positionals, arg)
			continue
		}
		flag, value, attached := strings.Cut(arg, "=")
		switch {
		case !attached && (flag == "--yes" || flag == "-y"):
			o.yes = true
			continue
		case !attached && flag == "--force":
			o.force = true
			continue
		case !attached && (flag == "--dry-run" || flag == "-n"):
			o.dryRun = true
			continue
		case !slices.Contains([]string{"--agent", "--identity", "--variant"}, flag):
			return o, fmt.Errorf("unrecognized argument %q", arg)
		}
		if !attached {
			if len(args) == 0 || strings.HasPrefix(args[0], "-") {
				return o, fmt.Errorf("%s requires a value", flag)
			}
			value, args = args[0], args[1:]
		}
		switch flag {
		case "--agent":
			o.agents = append(o.agents, value)
		case "--identity":
			o.identity = value
		case "--variant":
			o.variant = value
		}
	}
	if len(positionals) > 1 {
		return o, errors.New("invalid number of arguments for refresh")
	}
	if len(positionals) == 1 {
		o.target = positionals[0]
	}
	return o, nil
}

func refreshIso(seconds int64) string {
	return time.Unix(seconds, 0).UTC().Format("2006-01-02T15:04:05Z")
}

func refreshObject(data []byte) map[string]json.RawMessage {
	var object map[string]json.RawMessage
	if !utf8.Valid(data) || json.Unmarshal(data, &object) != nil {
		return nil
	}
	return object
}

func refreshMember(raw json.RawMessage) map[string]json.RawMessage {
	if raw == nil {
		return nil
	}
	return refreshObject(raw)
}

func claudeExpiry(data []byte) (int64, bool) {
	oauth := refreshMember(refreshObject(data)["claudeAiOauth"])
	raw := bytes.TrimSpace(oauth["expiresAt"])
	if !refreshInteger.Match(raw) {
		return 0, false
	}
	value, err := strconv.ParseInt(string(raw), 10, 64)
	return value, err == nil && value >= 0 && value < refreshMaxExpiryMS
}

func codexRefreshed(data []byte) ([2]int64, bool) {
	var text string
	if json.Unmarshal(refreshObject(data)["last_refresh"], &text) != nil {
		return [2]int64{}, false
	}
	match := refreshTimestamp.FindStringSubmatch(text)
	if match == nil {
		return [2]int64{}, false
	}
	var number [6]int
	for i := range number {
		number[i], _ = strconv.Atoi(match[i+1])
	}
	year, month, day, hour, minute, second := number[0], number[1], number[2], number[3], number[4], number[5]
	if year < 1 || month < 1 || month > 12 || day < 1 || hour > 23 || minute > 59 || second > 59 ||
		day > time.Date(year, time.Month(month+1), 0, 0, 0, 0, 0, time.UTC).Day() {
		return [2]int64{}, false
	}
	var offset int64
	if match[8] != "Z" {
		hours, _ := strconv.Atoi(match[8][1:3])
		minutes, _ := strconv.Atoi(match[8][4:6])
		offset = int64(hours*3600 + minutes*60)
		if offset >= 86400 {
			return [2]int64{}, false
		}
		if match[8][0] == '-' {
			offset = -offset
		}
	}
	nanos, _ := strconv.ParseInt((match[7] + "000000000")[:9], 10, 64)
	return [2]int64{time.Date(year, time.Month(month), day, hour, minute, second, 0, time.UTC).Unix() - offset, nanos}, true
}

func describeClaude(c refreshContent, nowMS int64) string {
	switch {
	case !c.present:
		return "missing"
	}
	expiry, ok := claudeExpiry(c.data)
	switch {
	case !ok:
		return "no readable expiry"
	case expiry == 0:
		return "expired (expiresAt 0)"
	case expiry <= nowMS:
		return "expired " + refreshIso(expiry/1000)
	}
	return "valid until " + refreshIso(expiry/1000)
}

func describeCodex(c refreshContent, _ int64) string {
	switch {
	case !c.present:
		return "missing"
	}
	refreshed, ok := codexRefreshed(c.data)
	if !ok {
		return "no readable last_refresh"
	}
	return "last_refresh " + refreshIso(refreshed[0])
}

func decideRefresh(agent string, host []byte, current refreshContent, force bool) (string, string) {
	switch {
	case !current.present:
		return "create", "target missing"
	case bytes.Equal(current.data, host):
		return "skip", "identical to host"
	case force:
		return "replace", "forced"
	}
	var targetKnown, hostKnown, older bool
	if agent == "claude" {
		t, ok1 := claudeExpiry(current.data)
		h, ok2 := claudeExpiry(host)
		targetKnown, hostKnown, older = ok1, ok2, h <= t
	} else {
		t, ok1 := codexRefreshed(current.data)
		h, ok2 := codexRefreshed(host)
		targetKnown, hostKnown, older = ok1, ok2, h[0] < t[0] || (h[0] == t[0] && h[1] <= t[1])
	}
	switch {
	case !hostKnown && targetKnown:
		return "skip", "host file has no usable date; the dated target is kept (--force replaces it)"
	case !hostKnown:
		return "replace", "cannot compare dates"
	case !targetKnown:
		return "replace", "target has no usable date"
	case older:
		return "skip", "target is not older than host (--force replaces it)"
	}
	return "replace", "host is newer"
}

func checkRefreshHostPath(path, text string) error {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return nil
	}
	if !primitives.Owned(info) || info.Mode().Perm()&0022 != 0 {
		return fmt.Errorf("host path %s is not owned by you or is group/world-writable; refusing to read logins from it (chmod go-w %s)", text, text)
	}
	return nil
}

func refreshUnusable(path string) error {
	return fmt.Errorf("target %s cannot be used: it is a symlink, not a single-link regular file, or over the %d-byte limit; refusing to replace it", path, primitives.MaxFile)
}

func readRefreshHost(host, rel string, force bool) ([]byte, bool, error) {
	path := filepath.Join(host, rel)
	if dir := filepath.Dir(path); dir != host {
		if err := checkRefreshHostPath(dir, "~/"+strings.TrimPrefix(dir, host+"/")); err != nil {
			return nil, false, err
		}
	}
	if err := checkRefreshHostPath(path, "~/"+rel); err != nil {
		return nil, false, err
	}
	data, _, err := primitives.ReadFile(path, primitives.MaxFile)
	if errors.Is(err, os.ErrNotExist) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, fmt.Errorf("host file ~/%s cannot be used: it is a symlink, not a single-link regular file, or over the %d-byte limit", rel, primitives.MaxFile)
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return nil, false, fmt.Errorf("host file ~/%s is empty; refusing to copy it over a login", rel)
	}
	if len(refreshObject(data)) == 0 {
		return nil, false, fmt.Errorf("host file ~/%s is not a non-empty JSON object; refusing to copy it over a login", rel)
	}
	if expiry, ok := claudeExpiry(data); rel == refreshClaudeCredentials && ok && expiry == 0 && !force {
		return nil, false, fmt.Errorf("host file ~/%s has expiresAt 0 (logged out); refusing to copy it (--force overrides)", rel)
	}
	return data, true, nil
}

func readRefreshTarget(home, rel string) (refreshContent, error) {
	path := filepath.Join(home, rel)
	data, _, err := primitives.ReadFile(path, primitives.MaxFile)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return refreshContent{}, nil
	case err != nil:
		return refreshContent{}, refreshUnusable(path)
	}
	return refreshContent{present: true, data: data}, nil
}

func readRefreshAt(parent *os.Root, name, path string) (refreshContent, error) {
	data, err := authOpenRead(parent, name)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return refreshContent{}, nil
	case err != nil:
		return refreshContent{}, refreshUnusable(path)
	}
	return refreshContent{present: true, data: data}, nil
}

func hostOAuthAccount(data []byte) ([]byte, bool) {
	raw := refreshObject(data)["oauthAccount"]
	if len(raw) == 0 || raw[0] != '{' {
		return nil, false
	}
	var compact bytes.Buffer
	if json.Compact(&compact, raw) != nil {
		return nil, false
	}
	return compact.Bytes(), true
}

func mergeOAuthAccount(content, account []byte) []byte {
	const space = " \t\r\n"
	stripped := bytes.TrimRight(content, space)
	head := bytes.TrimRight(stripped[:len(stripped)-1], space)
	separator := []byte(",")
	if bytes.HasSuffix(head, []byte("{")) {
		separator = nil
	}
	var out []byte
	out = append(out, head...)
	out = append(out, separator...)
	out = append(out, "\n  \"oauthAccount\": "...)
	out = append(out, account...)
	out = append(out, "\n}"...)
	return append(out, content[len(stripped):]...)
}

func planRefreshClaudeState(host, home string, credentials refreshAction) (refreshAction, error) {
	skip := func(reason string) (refreshAction, error) {
		return refreshAction{agent: "claude", rel: refreshClaudeState, kind: "skip", reason: reason}, nil
	}
	if credentials.kind == "skip" && credentials.reason != "identical to host" {
		return skip("claude login not refreshed")
	}
	current, err := readRefreshTarget(home, refreshClaudeState)
	if err != nil {
		return refreshAction{}, err
	}
	if !current.present {
		return skip("target missing; claude creates it on first run")
	}
	object := refreshObject(current.data)
	if object == nil {
		return skip("target is not a readable JSON object")
	}
	if _, ok := object["oauthAccount"]; ok {
		return skip("target already has oauthAccount")
	}
	path := filepath.Join(host, refreshClaudeState)
	if checkRefreshHostPath(path, "~/"+refreshClaudeState) != nil {
		return skip("host .claude.json is not available")
	}
	data, _, err := primitives.ReadFile(path, primitives.MaxFile)
	if err != nil {
		return skip("host .claude.json is not available")
	}
	account, ok := hostOAuthAccount(data)
	if !ok {
		return skip("host .claude.json has no oauthAccount")
	}
	return refreshAction{agent: "claude", rel: refreshClaudeState, kind: "merge", reason: "oauthAccount only",
		content: mergeOAuthAccount(current.data, account), current: current}, nil
}

type refreshLive struct {
	containers []refreshContainer
	processes  []refreshProcess
	unknown    []string
}

type refreshContainer struct {
	id      string
	sources []string
}

type refreshProcess struct {
	pid, program string
	paths        []string
}

func refreshReal(path string) string {
	resolved, err := primitives.ResolvePath(path, false)
	if err != nil {
		return path
	}
	return resolved
}

func refreshUnder(path, home string) bool {
	real := refreshReal(path)
	return real == home || strings.HasPrefix(real, strings.TrimRight(home, "/")+"/")
}

func collectRefreshLive() refreshLive {
	var live refreshLive
	runtime := os.Getenv("SILOAI_RUNTIME")
	if runtime == "" {
		for _, name := range []string{"podman", "docker"} {
			if _, err := exec.LookPath(name); err == nil {
				runtime = name
				break
			}
		}
	}
	if runtime == "" {
		live.unknown = append(live.unknown, "no container runtime (podman or docker) found")
	} else {
		failed := func() { live.unknown = append(live.unknown, "cannot query "+runtime+" for running containers") }
		ctx, cancel := context.WithTimeout(context.Background(), refreshQueryTimeout)
		defer cancel()
		listed, err := exec.CommandContext(ctx, runtime, "ps", "-q").Output()
		if err != nil {
			failed()
		} else if ids := strings.Fields(string(listed)); len(ids) > 0 {
			args := append([]string{"inspect", "--format", "{{.Id}}{{range .Mounts}}\t{{.Source}}{{end}}{{\"\\n\"}}"}, ids...)
			inspected, err := exec.CommandContext(ctx, runtime, args...).Output()
			if err != nil {
				failed()
			}
			for _, line := range strings.Split(string(inspected), "\n") {
				if line != "" && err == nil {
					fields := strings.Split(line, "\t")
					live.containers = append(live.containers, refreshContainer{id: fields[0][:min(12, len(fields[0]))], sources: fields[1:]})
				}
			}
		}
	}
	if _, err := os.Stat("/proc/self"); err != nil {
		return live
	}
	entries, _ := os.ReadDir("/proc")
	for _, entry := range entries {
		pid := entry.Name()
		if _, err := strconv.Atoi(pid); err != nil || pid == strconv.Itoa(os.Getpid()) {
			continue
		}
		data, err := os.ReadFile("/proc/" + pid + "/cmdline")
		if err != nil {
			continue
		}
		var args []string
		for _, arg := range bytes.Split(data, []byte{0}) {
			if len(arg) > 0 {
				args = append(args, strings.ToValidUTF8(string(arg), "\uFFFD"))
			}
		}
		if len(args) == 0 {
			continue
		}
		program := filepath.Base(args[0])
		if !strings.HasPrefix(program, "virtiofsd") && !strings.HasPrefix(program, "qemu-system") {
			continue
		}
		var paths []string
		for _, arg := range args[1:] {
			paths = append(paths, arg)
			if _, value, ok := strings.Cut(arg, "="); ok && strings.HasPrefix(arg, "--") {
				paths = append(paths, value)
			}
			for _, kv := range strings.Split(arg, ",") {
				if value, ok := strings.CutPrefix(kv, "path="); ok {
					paths = append(paths, value)
				}
			}
		}
		live.processes = append(live.processes, refreshProcess{pid: pid, program: program, paths: paths})
	}
	return live
}

func refreshSessionsOf(home string, live refreshLive) []string {
	wanted := refreshReal(home)
	var found []string
	for _, c := range live.containers {
		for _, source := range c.sources {
			if filepath.IsAbs(source) && refreshUnder(source, wanted) {
				found = append(found, "container "+c.id)
				break
			}
		}
	}
	for _, p := range live.processes {
		for _, path := range p.paths {
			if filepath.IsAbs(path) && refreshUnder(path, wanted) {
				found = append(found, fmt.Sprintf("process %s (%s)", p.pid, p.program))
				break
			}
		}
	}
	slices.Sort(found)
	return found
}

func planRefreshGroup(g *refreshGroup, host string, hosts map[string][]byte, nowMS int64, live refreshLive, force bool) error {
	home := g.target.home
	if refreshReal(home) == refreshReal(host) {
		return errors.New("the target is the host home itself; there is nothing to refresh")
	}
	if info, err := os.Lstat(home); err != nil || !info.IsDir() {
		return fmt.Errorf("target home %s does not exist; log in once inside the silo or use silo auth clone", home)
	}
	for _, agent := range g.agents {
		rel, describe := refreshClaudeCredentials, describeClaude
		if agent != "claude" {
			rel, describe = refreshCodexAuth, describeCodex
		}
		current, err := readRefreshTarget(home, rel)
		if err != nil {
			return err
		}
		hostData := hosts[rel]
		hostText := "missing"
		if hostData != nil {
			hostText = describe(refreshContent{present: true, data: hostData}, nowMS)
		}
		g.status = append(g.status, fmt.Sprintf("%s: target %s; host %s", agent, describe(current, nowMS), hostText))
		action := refreshAction{agent: agent, rel: rel, kind: "skip", reason: "no host file"}
		if hostData != nil {
			kind, reason := decideRefresh(agent, hostData, current, force)
			action = refreshAction{agent: agent, rel: rel, kind: kind, reason: reason, current: current}
			if kind != "skip" {
				action.content = hostData
			}
		}
		g.actions = append(g.actions, action)
		if agent == "claude" {
			state, err := planRefreshClaudeState(host, home, action)
			if err != nil {
				return err
			}
			g.actions = append(g.actions, state)
		}
	}
	if _, err := describeAuthStatus(g.target); err != nil {
		return err
	}
	var rels []string
	for _, a := range g.writes() {
		rels = append(rels, a.rel)
	}
	_, dirs := authManagedDirs(g.target, rels)
	created := map[string]bool{}
	for _, dir := range dirs {
		if created[filepath.Dir(dir)] {
			created[dir] = true
			continue
		}
		info, err := os.Lstat(dir)
		if errors.Is(err, os.ErrNotExist) {
			created[dir] = true
			continue
		}
		if err != nil {
			return err
		}
		if err := validateAuthDir(dir, info); err != nil {
			return err
		}
		if info.Mode().Perm()&0022 != 0 {
			g.tighten = append(g.tighten, dir)
		}
	}
	g.sessions = refreshSessionsOf(home, live)
	g.unknown = slices.Clone(live.unknown)
	return nil
}

func (g *refreshGroup) describe() string {
	lines := []string{"plan: refresh agent logins from the host home -> " + g.target.label, "status (metadata only, no token values):"}
	for _, s := range g.status {
		lines = append(lines, "  "+s)
	}
	lines = append(lines, "actions:")
	for _, a := range g.actions {
		var text string
		switch {
		case a.kind == "skip":
			text = fmt.Sprintf("skip (%s)", a.reason)
		case a.kind == "merge":
			text = fmt.Sprintf("merge %s (backup kept)", a.reason)
		case a.current.present:
			text = fmt.Sprintf("%s (%s; backup kept)", a.kind, a.reason)
		default:
			text = fmt.Sprintf("%s (%s)", a.kind, a.reason)
		}
		lines = append(lines, fmt.Sprintf("  %s %s: %s", a.agent, a.rel, text))
	}
	for _, dir := range g.tighten {
		lines = append(lines, fmt.Sprintf("  tighten %s to 0700 (group/other writable)", dir))
	}
	for _, session := range g.sessions {
		lines = append(lines, fmt.Sprintf("  running session: %s uses this home; a live agent may rewrite these files", session))
	}
	for _, reason := range g.unknown {
		lines = append(lines, "  cannot tell whether a session is running: "+reason)
	}
	return strings.Join(lines, "\n")
}

type refreshResult struct {
	action refreshAction
	backup string
}

func refreshBackupName(parent *os.Root, name, stamp string) (string, error) {
	candidate := name + ".bak-" + stamp
	for count := 2; ; count++ {
		_, err := parent.Lstat(candidate)
		if errors.Is(err, os.ErrNotExist) {
			return candidate, nil
		}
		if err != nil {
			return "", err
		}
		candidate = fmt.Sprintf("%s.bak-%s-%d", name, stamp, count)
	}
}

func writeRefreshBackup(parent *os.Root, name string, content []byte) error {
	file, err := parent.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	_, err = file.Write(content)
	if err == nil {
		err = file.Chmod(0600)
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		parent.Remove(name)
	}
	return err
}

func executeRefreshGroup(g *refreshGroup) ([]refreshResult, error) {
	writes := g.writes()
	var rels []string
	for _, a := range writes {
		rels = append(rels, a.rel)
	}
	roots, dirPaths := authManagedDirs(g.target, rels)
	dirs := map[string]*os.Root{}
	defer func() {
		for _, dir := range dirs {
			dir.Close()
		}
	}()
	if err := pinAuthRoots(dirs, roots, g.target.stateDir != ""); err != nil {
		return nil, err
	}
	pin := func(path string) error {
		if dirs[path] != nil {
			return nil
		}
		child, err := openAuthTargetDir(dirs[filepath.Dir(path)], path)
		if err == nil {
			dirs[path] = child
		}
		return err
	}
	// WARN: create no directories under the home until the home lock is held.
	for _, path := range dirPaths {
		if primitives.Contains(path, g.target.home) {
			if err := pin(path); err != nil {
				return nil, err
			}
		}
	}
	lock, err := authTargetHomeLock(dirs[g.target.home], g.target.label)
	if err != nil {
		return nil, err
	}
	defer lock.Close()
	for _, path := range dirPaths {
		if err := pin(path); err != nil {
			return nil, err
		}
	}
	for _, a := range writes {
		dst := filepath.Join(g.target.home, a.rel)
		current, err := readRefreshAt(dirs[filepath.Dir(dst)], filepath.Base(dst), dst)
		if err != nil {
			return nil, err
		}
		if !current.equal(a.current) {
			return nil, fmt.Errorf("target %s changed after the refresh was planned; review it and retry", dst)
		}
	}

	meta := dirs[g.target.meta]
	provenance := filepath.Base(g.target.provenance)
	oldRecord, err := readRefreshAt(meta, provenance, g.target.provenance)
	if err != nil {
		return nil, err
	}
	old := oldRecord.data
	if !oldRecord.present {
		old = nil
	}
	record := authProvenance{ClonedAt: time.Now().UTC().Format(time.RFC3339), ClonedFrom: "host", Files: rels,
		Mode: "host-refresh", State: "in-progress", Version: 1}
	writeProvenance := func() error {
		data, err := json.MarshalIndent(record, "", "  ")
		if err != nil {
			return err
		}
		return primitives.AtomicWriteAt(meta, provenance, append(data, '\n'), 0600)
	}
	if err := writeProvenance(); err != nil {
		return nil, err
	}

	stamp := time.Now().UTC().Format("20060102T150405Z")
	var changes []authMutation
	var results []refreshResult
	transfer := func(a refreshAction) error {
		dst := filepath.Join(g.target.home, a.rel)
		parent, name := dirs[filepath.Dir(dst)], filepath.Base(dst)
		change := authMutation{parent: parent, name: name}
		backup := ""
		if a.current.present {
			candidate, err := refreshBackupName(parent, name, stamp)
			if err != nil {
				return err
			}
			if err := writeRefreshBackup(parent, candidate, a.current.data); err != nil {
				return err
			}
			change.backup = candidate
			backup = filepath.Join(filepath.Dir(a.rel), candidate)
		}
		changes = append(changes, change)
		if err := primitives.AtomicWriteAt(parent, name, a.content, 0600); err != nil {
			return err
		}
		results = append(results, refreshResult{a, backup})
		return nil
	}
	var transferErr error
	for _, a := range writes {
		if transferErr = transfer(a); transferErr != nil {
			break
		}
	}
	if transferErr == nil {
		record.State = "complete"
		transferErr = writeProvenance()
	}
	if transferErr != nil {
		if err := rollbackAuthChanges(changes); err != nil {
			authWarn("rollback of %s was incomplete; %s stays in-progress: %v", g.target.label, g.target.provenance, err)
		} else {
			var restoreErr error
			if old == nil {
				restoreErr = unlinkAuthEntry(meta, provenance)
			} else {
				restoreErr = primitives.AtomicWriteAt(meta, provenance, old, 0600)
			}
			if restoreErr != nil {
				authWarn("could not restore %s after rollback: %v", g.target.provenance, restoreErr)
			}
		}
		return nil, transferErr
	}
	return results, nil
}

func refreshHomeAgent(agent string) (string, error) {
	requested := os.Getenv("SILOAI_HOME_AGENT")
	if requested == "" {
		return agent, nil
	}
	canonical, err := canonicalAuthAgent(requested, true)
	if err != nil || canonical == "shell" {
		return "", fmt.Errorf("SILOAI_HOME_AGENT must name an agent (claude, codex, pi, …), not '%s'", requested)
	}
	if agent != "" && agent != "shell" {
		return "", fmt.Errorf("SILOAI_HOME_AGENT applies to shell and plain commands, not to the agent '%s'", agent)
	}
	return canonical, nil
}

func refreshSelectedAgents(requested []string) (refresh, reported []string, err error) {
	var names []string
	for _, raw := range requested {
		name, err := canonicalAuthAgent(raw, false)
		if err != nil {
			return nil, nil, err
		}
		if name == "antigravity" {
			name = "agy"
		}
		known := name == "claude" || name == "codex"
		var listed []string
		for _, entry := range refreshNotRefreshable {
			known = known || entry[0] == name
			listed = append(listed, entry[0])
		}
		if !known {
			return nil, nil, fmt.Errorf("cannot refresh agent '%s' (refreshable: claude, codex; reported only: %s)", raw, strings.Join(listed, ", "))
		}
		if !slices.Contains(names, name) {
			names = append(names, name)
		}
	}
	if len(names) == 0 {
		for _, entry := range refreshNotRefreshable {
			reported = append(reported, entry[0])
		}
		return []string{"claude", "codex"}, reported, nil
	}
	for _, name := range names {
		if name == "claude" || name == "codex" {
			refresh = append(refresh, name)
		} else {
			reported = append(reported, name)
		}
	}
	return refresh, reported, nil
}

func printRefreshReported(reported []string) {
	fmt.Println("not refreshable from host files:")
	for _, entry := range refreshNotRefreshable {
		if slices.Contains(reported, entry[0]) {
			fmt.Printf("  %s: %s; log in inside the silo: %s\n", entry[0], entry[1], entry[2])
		}
	}
}

func runAuthRefresh(args []string) error {
	o, err := parseRefreshOptions(args)
	if err != nil {
		return err
	}
	host := os.Getenv("HOME")
	if host == "" || !filepath.IsAbs(host) {
		return errors.New("HOME is not set to an absolute path; cannot locate the host home")
	}
	if host, err = primitives.ResolvePath(host, false); err != nil {
		return err
	}
	if parts := strings.Split(host, "/"); slices.Contains(parts, projecthome.HomeDir) || slices.Contains(parts, projecthome.HomesDir) {
		return fmt.Errorf("HOME %s is inside a silo home; refusing to use it as the host home", host)
	}
	if err := checkRefreshHostPath(host, "~"); err != nil {
		return err
	}
	refresh, reported, err := refreshSelectedAgents(o.agents)
	if err != nil {
		return err
	}
	if len(refresh) == 0 {
		printRefreshReported(reported)
		return errors.New("nothing to refresh: --agent names only logins that cannot be refreshed from host files")
	}
	if o.variant == "" {
		o.variant = os.Getenv("SILOAI_VARIANT")
	}
	groups := map[string]*refreshGroup{}
	var order []string
	for _, agent := range refresh {
		projectAgent, err := refreshHomeAgent(agent)
		if err != nil {
			return err
		}
		target, err := resolveAuthSilo(o.target, host, agent, o.identity, o.variant, false, projectAgent)
		if err != nil {
			return err
		}
		if groups[target.home] == nil {
			groups[target.home] = &refreshGroup{target: target}
			order = append(order, target.home)
		}
		groups[target.home].agents = append(groups[target.home].agents, agent)
	}
	hosts := map[string][]byte{}
	for _, agent := range refresh {
		rel := refreshClaudeCredentials
		if agent == "codex" {
			rel = refreshCodexAuth
		}
		data, found, err := readRefreshHost(host, rel, o.force)
		if err != nil {
			return err
		}
		if found {
			hosts[rel] = data
		}
	}
	nowMS := time.Now().UnixMilli()
	live := collectRefreshLive()
	var plans, todo []*refreshGroup
	for _, key := range order {
		group := groups[key]
		if err := planRefreshGroup(group, host, hosts, nowMS, live, o.force); err != nil {
			return err
		}
		fmt.Println(group.describe())
		plans = append(plans, group)
	}
	if len(reported) > 0 {
		printRefreshReported(reported)
	}
	fmt.Print(refreshWarning)
	if o.dryRun {
		for _, g := range plans {
			if len(g.sessions) > 0 || len(g.unknown) > 0 {
				fmt.Println("a real run needs --yes while a session of the silo is running or cannot be ruled out")
				break
			}
		}
		fmt.Println("dry run: nothing written")
		return nil
	}
	for _, g := range plans {
		if len(g.writes()) > 0 {
			todo = append(todo, g)
		}
	}
	if len(todo) == 0 {
		fmt.Println("nothing to refresh")
		return nil
	}
	for _, g := range todo {
		if o.yes {
			continue
		}
		if len(g.sessions) > 0 {
			return fmt.Errorf("refusing to refresh %s: a session is running (%s); a live agent may rewrite the files. Stop it or pass --yes", g.target.label, strings.Join(g.sessions, ", "))
		}
		if len(g.unknown) > 0 {
			return fmt.Errorf("refusing to refresh %s: cannot tell whether a session is running (%s). Pass --yes to proceed anyway", g.target.label, strings.Join(g.unknown, "; "))
		}
	}
	if !o.yes {
		if !authIsTerminal(os.Stdin) || !authIsTerminal(os.Stdout) {
			return errors.New("refusing to refresh credentials non-interactively without --yes")
		}
		count := 0
		for _, g := range todo {
			count += len(g.writes())
		}
		_, _ = fmt.Fprint(os.Stderr, refreshWarning)
		_, _ = fmt.Fprintf(os.Stderr, "Refresh %d login file(s) from the host home? [y/N]: ", count)
		reply, _ := bufio.NewReader(os.Stdin).ReadString('\n')
		if !slices.Contains([]string{"yes", "y"}, strings.ToLower(strings.TrimSpace(reply))) {
			return exitCodeError{code: 1, msg: "cancelled; target credentials left unchanged"}
		}
	}
	for _, g := range todo {
		results, err := executeRefreshGroup(g)
		if err != nil {
			return err
		}
		for _, r := range results {
			verb := "wrote"
			switch {
			case r.action.kind == "merge":
				verb = "merged oauthAccount into"
			case r.backup != "":
				verb = "replaced"
			}
			suffix := ""
			if r.backup != "" {
				suffix = " (backup " + r.backup + ")"
			}
			fmt.Printf("%s %s in %s%s\n", verb, r.action.rel, g.target.label, suffix)
		}
		fmt.Printf("refreshed %d file(s) in %s\n", len(g.writes()), g.target.label)
	}
	return nil
}
