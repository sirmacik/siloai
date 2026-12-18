package trusted

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	"siloai/core/internal/primitives"
)

var (
	CredentialDirs  = []string{".ssh", ".aws", ".azure", ".gnupg"}
	AgentStateDirs  = []string{".claude", ".codex", ".gemini", ".antigravity", ".antigravitycli", ".vibe", ".pi", ".serena", ".claude-mem"}
	PrivateHomeDirs = append(append([]string{".config", ".local", ".cache", ".npm"}, CredentialDirs...), AgentStateDirs...)

	LoginFileNames   = []string{"keys.json", "auth.json", "credentials.json", ".credentials.json"}
	HistoryFileNames = []string{"logs.db", "embeddings.db"}

	AgentLoginFiles = []string{
		".claude/.credentials.json",
		".claude.json",
		".codex/auth.json",
		".pi/agent/auth.json",
		".pi/agent/mcp-auth.json",
		".vibe/.env",
		".config/gh/hosts.yml",
		".config/llm/keys.json",
		".gemini/oauth_creds.json",
		".gemini/google_accounts.json",
		".gemini/antigravity-cli/antigravity-oauth-token",
	}

	OverlayDenyDirs = append([]string{
		".claude/backups",
		".npm/_cacache",
		".npm/_logs",
		".codex/tmp",
		".codex/log",
		".codex/packages",
		".pi/agent/sessions",
		".local/share",
		".local/share/keyrings",
		".config/antigravity",
		".local/state",
		".cache",
	}, CredentialDirs...)

	OverlayDenySuffixes = []string{".db", "-wal", "-shm"}

	envPattern  = regexp.MustCompile(`^[A-Z_][A-Z0-9_]*$`)
	reservedEnv = strings.Fields("HOME PATH SHELL ENV BASH_ENV IFS CDPATH GLOBIGNORE SHELLOPTS BASHOPTS PS4 PYTHONPATH PYTHONHOME NODE_OPTIONS RUBYOPT PERL5OPT PERL5LIB ZDOTDIR TMPDIR LLM_USER_PATH GH_TOKEN GITHUB_TOKEN SSH_AUTH_SOCK SSH_AGENT_PID DBUS_SESSION_BUS_ADDRESS DOCKER_HOST CONTAINER_HOST CONTAINER_CONNECTION EMACS_SOCKET_NAME BROWSER")
)

func ValidateEnvNames(names []string) error {
	for _, name := range names {
		if !envPattern.MatchString(name) {
			return errors.New("invalid data_env variable name")
		}
		if slices.Contains(reservedEnv, name) ||
			strings.HasPrefix(name, "SILOAI_") ||
			strings.HasPrefix(name, "BASH_FUNC_") ||
			strings.HasPrefix(name, "LD_") ||
			strings.HasPrefix(name, "DYLD_") ||
			strings.HasPrefix(name, "XDG_") {
			return fmt.Errorf("reserved data_env variable: %s", name)
		}
	}
	return nil
}

func SandboxCapabilities(harden bool, network, gatewaySocket, adapter string, isolated bool) ([]string, error) {
	if !slices.Contains([]string{"open", "none", "gateway"}, network) {
		return nil, errors.New("unsupported data network mode")
	}
	var caps []string
	if network != "open" {
		if !harden {
			return nil, errors.New("constrained networking requires runtime hardening")
		}
		caps = append(caps, "enforced-egress")
	}
	if network == "gateway" {
		if runtime.GOOS == "darwin" {
			return nil, errors.New("network: gateway is not supported on macOS (a host Unix socket does not cross the Docker Desktop or podman machine VM); use network: open for this variant")
		}
		if isolated || gatewaySocket == "" {
			return nil, errors.New("gateway requires a scoped non-isolated socket grant")
		}
		caps = append(caps, "service-transport")
	} else if gatewaySocket != "" {
		return nil, errors.New("gateway socket requires gateway networking")
	}
	if harden {
		if runtime.GOOS != "linux" || adapter == "container" {
			return nil, errors.New("runtime hardening is unavailable on this adapter")
		}
		caps = append(caps, "runtime-hardening")
	}
	slices.Sort(caps)
	return caps, nil
}

func OverlayDenied(relative string) bool {
	text := path.Clean(relative)
	if slices.Contains(AgentLoginFiles, text) {
		return true
	}
	base := path.Base(text)
	for _, suffix := range OverlayDenySuffixes {
		if strings.HasSuffix(base, suffix) {
			return true
		}
	}
	for _, d := range OverlayDenyDirs {
		if text == d || strings.HasPrefix(text, d+"/") {
			return true
		}
	}
	return false
}

func TargetPath(value string) (string, error) {
	if !primitives.NormalizedRelative(value) || value == "." || value == ".." {
		return "", errors.New("config target must be a normalized home-relative file path")
	}
	if strings.ContainsAny(value, ":\n\r") {
		return "", errors.New("config target contains unsupported separators")
	}
	base := path.Base(value)
	first, _, _ := strings.Cut(value, "/")
	if slices.Contains(LoginFileNames, base) || slices.Contains(HistoryFileNames, base) || slices.Contains(CredentialDirs, first) {
		return "", errors.New("use explicit auth grants, not trusted-config import, for credentials/history")
	}
	return value, nil
}

func SnapshotDenied(relative string) bool {
	if OverlayDenied(relative) {
		return true
	}
	_, err := TargetPath(relative)
	return err != nil
}

func ExpandRoot(value, hostHome string) string {
	if strings.HasPrefix(value, "~/") {
		return filepath.Join(hostHome, value[2:])
	}
	return value
}

// WHY: set by projecthome (which imports this package) so registered projects (adr-015) resolve their
// config and state directories without an import cycle.
var ProjectPrivateDirs func(tree string) []string

func privateDirs(tree string) []string {
	if tree == "" {
		return nil
	}
	if ProjectPrivateDirs != nil {
		return ProjectPrivateDirs(tree)
	}
	return []string{filepath.Join(tree, ".silo"), filepath.Join(tree, ".silo-home"), filepath.Join(tree, ".silo-homes")}
}

type RootNote struct {
	Kind    string
	Target  string
	Message string
}

func ResolveRoots(values []string, hostHome, tree string) ([]string, []RootNote, error) {
	var roots []string
	var notes []RootNote
	privates := privateDirs(tree)
	for _, value := range values {
		expanded := ExpandRoot(value, hostHome)
		if _, err := os.Stat(expanded); err != nil {
			if os.IsNotExist(err) {
				notes = append(notes, RootNote{Kind: "missing", Target: value, Message: "approved root does not exist"})
				continue
			}
			return nil, nil, err
		}
		resolved, err := primitives.ResolvePath(expanded, true)
		if err != nil {
			return nil, nil, err
		}
		if primitives.Contains(resolved, hostHome) {
			return nil, nil, fmt.Errorf("snapshot root %s contains the host home; list narrower roots", value)
		}
		for _, priv := range privates {
			if primitives.Contains(resolved, priv) || primitives.Contains(priv, resolved) {
				return nil, nil, fmt.Errorf("snapshot root %s overlaps %s", value, priv)
			}
		}
		roots = append(roots, resolved)
	}
	return roots, notes, nil
}

func ResolveSource(srcPath, relative string, roots []string, hostHome, tree string) (string, string) {
	resolved, err := primitives.ResolvePath(srcPath, true)
	if err != nil {
		return "", "broken or looping symlink"
	}
	if SnapshotDenied(relative) || SnapshotDenied(filepath.Base(resolved)) {
		return "", "deny-listed credential/state path"
	}
	if primitives.Contains(hostHome, resolved) {
		rel, err := filepath.Rel(hostHome, resolved)
		if err == nil && SnapshotDenied(filepath.ToSlash(rel)) {
			return "", "resolves to a deny-listed credential/state path"
		}
	}
	for _, priv := range privateDirs(tree) {
		if primitives.Contains(priv, resolved) {
			return "", fmt.Sprintf("resolves into %s", filepath.Base(priv))
		}
	}
	inside := false
	for _, r := range roots {
		if primitives.Contains(r, resolved) {
			inside = true
			break
		}
	}
	if !inside {
		return "", "resolves outside the approved snapshot roots"
	}
	info, err := os.Lstat(resolved)
	if err != nil || !info.Mode().IsRegular() {
		return "", "not a regular file"
	}
	if !primitives.Owned(info) {
		return "", "not owned by you"
	}
	if st, ok := info.Sys().(*syscall.Stat_t); ok && st.Nlink != 1 {
		return "", "hard-linked file (possible credential alias)"
	}
	return resolved, ""
}

func GitIdentity(data []byte) ([]byte, error) {
	dir, err := os.MkdirTemp("", "siloai-git-identity-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(dir)
	src := filepath.Join(dir, "input")
	if err := os.WriteFile(src, data, 0600); err != nil {
		return nil, err
	}
	values := map[string]string{}
	for _, key := range []string{"name", "email"} {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		cmd := exec.CommandContext(ctx, "git", "config", "--no-includes", "--file", src, "--null", "--get-all", "user."+key)
		cmd.Env = []string{
			"PATH=/usr/bin:/bin:/run/current-system/sw/bin",
			"HOME=" + dir,
			"GIT_CONFIG_NOSYSTEM=1",
		}
		var stdout bytes.Buffer
		cmd.Stdout = &stdout
		err := cmd.Run()
		cancel()
		if err != nil {
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) && exitErr.ExitCode() == 1 {
				continue
			}
			return nil, errors.New("invalid Git identity configuration")
		}
		raw := stdout.String()
		parts := strings.Split(raw, "\x00")
		if len(parts) > 0 && parts[len(parts)-1] == "" {
			parts = parts[:len(parts)-1]
		}
		if len(parts) != 1 || parts[0] == "" {
			return nil, errors.New("Git identity must contain a single printable value per field")
		}
		for i := 0; i < len(parts[0]); i++ {
			if parts[0][i] < 32 {
				return nil, errors.New("Git identity must contain a single printable value per field")
			}
		}
		values[key] = parts[0]
	}
	if len(values) == 0 {
		return nil, errors.New("no explicit user.name or user.email to import")
	}
	var out strings.Builder
	out.WriteString("[user]\n")
	for _, key := range []string{"name", "email"} {
		if val, ok := values[key]; ok {
			escaped := strings.ReplaceAll(strings.ReplaceAll(val, `\`, `\\`), `"`, `\"`)
			fmt.Fprintf(&out, "\t%s = \"%s\"\n", key, escaped)
		}
	}
	return []byte(out.String()), nil
}
