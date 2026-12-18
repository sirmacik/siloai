package main

import (
	"crypto/sha256"
	"errors"
	"flag"
	"fmt"
	"os"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"unicode"

	"siloai/core/internal/jsonout"
	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

var (
	identityPattern = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$`)
	envPattern      = regexp.MustCompile(`^[A-Z_][A-Z0-9_]*$`)
	reservedEnv     = strings.Fields("HOME PATH SHELL ENV BASH_ENV IFS CDPATH GLOBIGNORE SHELLOPTS BASHOPTS PS4 PYTHONPATH PYTHONHOME NODE_OPTIONS RUBYOPT PERL5OPT PERL5LIB ZDOTDIR TMPDIR LLM_USER_PATH GH_TOKEN GITHUB_TOKEN SSH_AUTH_SOCK SSH_AGENT_PID DBUS_SESSION_BUS_ADDRESS DOCKER_HOST CONTAINER_HOST CONTAINER_CONNECTION EMACS_SOCKET_NAME BROWSER")
	privateHome     = strings.Fields(".config .local .cache .npm .ssh .aws .azure .gnupg .claude .codex .gemini .antigravity .antigravitycli .vibe .pi .serena .claude-mem")
)

func parseOptions(name string, args []string, values map[string]*string, switches map[string]*bool, required ...string) error {
	parser := flag.NewFlagSet(name, flag.ContinueOnError)
	for key, value := range values {
		parser.StringVar(value, key, *value, "")
	}
	for key, value := range switches {
		parser.BoolVar(value, key, false, "")
	}
	if err := parser.Parse(args); err != nil {
		return err
	}
	if parser.NArg() != 0 {
		return fmt.Errorf("unexpected argument %q", parser.Arg(0))
	}
	seen := map[string]bool{}
	parser.Visit(func(f *flag.Flag) { seen[f.Name] = true })
	for _, key := range required {
		if !seen[key] {
			return fmt.Errorf("--%s is required", key)
		}
	}
	return nil
}

func sortedWords(value string) []string {
	words := strings.FieldsFunc(value, func(r rune) bool { return unicode.IsSpace(r) || (r >= 0x1c && r <= 0x1f) })
	slices.Sort(words)
	return slices.Compact(words)
}

func digest(data []byte) string { return fmt.Sprintf("%x", sha256.Sum256(data)) }

type workspaceError string

func (e workspaceError) Error() string { return string(e) }

func checkWorkspace(home, workspace string) error {
	if primitives.Contains(workspace, home) {
		return workspaceError(fmt.Sprintf("workspace %s contains the host home %s", workspace, home))
	}
	for _, name := range privateHome {
		private, err := primitives.ResolvePath(home+"/"+name, false)
		if err != nil {
			return err
		}
		if primitives.Contains(private, workspace) {
			return workspaceError(fmt.Sprintf("workspace %s is inside the private host directory %s", workspace, private))
		}
	}
	return nil
}

type policyOptions struct {
	home, project, agent, identity, env, gh, required, storage, adapter, harden, network, gateway, image, config string
	isolated, checkInputs, workspaceOnly                                                                         bool
}

func dataPolicy(args []string) error {
	o := policyOptions{identity: "default", gh: "false", harden: "false", adapter: "podman", network: "open"}
	err := parseOptions("data_policy", args, map[string]*string{
		"home": &o.home, "project": &o.project, "agent": &o.agent, "identity": &o.identity,
		"env-names": &o.env, "gh": &o.gh, "required": &o.required, "state-root": &o.storage,
		"runtime": &o.adapter, "harden": &o.harden, "network": &o.network, "gateway-socket": &o.gateway,
		"image": &o.image, "config": &o.config,
	}, map[string]*bool{"isolated": &o.isolated, "check-inputs": &o.checkInputs, "workspace-only": &o.workspaceOnly}, "home", "project", "agent")
	if err != nil {
		return err
	}
	result, err := o.resolve()
	var workspace workspaceError
	switch {
	case errors.As(err, &workspace):
		return fmt.Errorf("siloai: data policy: %w\n  run from a project directory, or use: silo x <agent> (isolated: no workspace mount)", err)
	case err != nil:
		return fmt.Errorf("siloai: data policy: %w", err)
	case result == nil:
		return nil
	}
	if o.checkInputs {
		if o.network == "gateway" && !trusted.ValidGateway(o.gateway, result["project"].(string), result["state_home"].(string)) {
			return errors.New("siloai: gateway transport unavailable")
		}
		masks := []string{}
		if !o.isolated {
			masks, err = trusted.CheckInputs(o.config, result["project"].(string), result["state_home"].(string), result["config_root"].(string))
			if err != nil {
				return fmt.Errorf("siloai: trusted inputs: %w", err)
			}
		}
		result["home_masks"] = masks
	}
	fmt.Println(jsonout.PythonASCII(result))
	return nil
}

func (o policyOptions) capabilities() ([]string, error) {
	caps := []string{"explicit-env", "no-ambient-auth", "scoped-state"}
	if !slices.Contains([]string{"open", "none", "gateway"}, o.network) {
		return nil, errors.New("unsupported data network mode")
	}
	if o.network != "open" {
		if o.harden != "true" {
			return nil, errors.New("constrained networking requires runtime hardening")
		}
		caps = append(caps, "enforced-egress")
	}
	if o.network == "gateway" {
		if runtime.GOOS == "darwin" {
			return nil, errors.New("network: gateway is not supported on macOS (a host Unix socket does not cross the Docker Desktop or podman machine VM); use network: open for this variant")
		}
		if o.isolated || o.gateway == "" {
			return nil, errors.New("gateway requires a scoped non-isolated socket grant")
		}
		caps = append(caps, "service-transport")
	} else if o.gateway != "" {
		return nil, errors.New("gateway socket requires gateway networking")
	}
	if o.harden == "true" {
		if runtime.GOOS != "linux" || o.adapter == "container" {
			return nil, errors.New("runtime hardening is unavailable on this adapter")
		}
		caps = append(caps, "runtime-hardening")
	}
	slices.Sort(caps)
	return caps, nil
}

func (o policyOptions) resolve() (map[string]any, error) {
	if (o.harden != "true" && o.harden != "false") || (o.gh != "true" && o.gh != "false") {
		return nil, errors.New("--harden and --gh require true or false")
	}
	if o.workspaceOnly && o.isolated {
		return nil, nil
	}
	if !o.workspaceOnly {
		if !slices.Contains([]string{"podman", "docker", "container", "vm"}, o.adapter) {
			return nil, errors.New("unsupported data-policy runtime")
		}
		if !identityPattern.MatchString(o.identity) {
			return nil, errors.New("data_identity must be a simple name of at most 64 characters")
		}
	}
	names := sortedWords(o.env)
	required := sortedWords(o.required)
	var caps []string
	if !o.workspaceOnly {
		for _, name := range names {
			if !envPattern.MatchString(name) {
				return nil, errors.New("invalid data_env variable name")
			}
			if reservedName(name) {
				return nil, fmt.Errorf("reserved data_env variable: %s", name)
			}
		}
		var err error
		caps, err = o.capabilities()
		if err != nil {
			return nil, err
		}
		var missing []string
		for _, capability := range required {
			if !slices.Contains(caps, capability) {
				missing = append(missing, capability)
			}
		}
		if len(missing) > 0 {
			return nil, fmt.Errorf("unsupported required data capability: %s", strings.Join(missing, ", "))
		}
	}
	home, err := primitives.ResolvePath(o.home, false)
	if err != nil {
		return nil, err
	}
	workspace, err := primitives.ResolvePath(o.project, true)
	if err != nil {
		return nil, err
	}
	if o.workspaceOnly {
		return nil, checkWorkspace(home, workspace)
	}
	if info, err := os.Stat(workspace); err != nil || !info.IsDir() {
		return nil, errors.New("workspace must be a directory")
	}
	if !o.isolated {
		if err := checkWorkspace(home, workspace); err != nil {
			return nil, err
		}
		if o.config != "" {
			resolved, err := primitives.ResolvePath(o.config, false)
			if err != nil {
				return nil, err
			}
			if primitives.Contains(workspace, resolved) {
				origin := ""
				if original, _ := primitives.Absolute(o.config); resolved != original {
					origin = " (resolved from " + o.config + ")"
				}
				return nil, workspaceError(fmt.Sprintf("workspace %s contains the siloai config %s%s; scoped policy configuration must be outside the writable workspace", workspace, resolved, origin))
			}
		}
		if primitives.Overlaps(workspace, "/home/dev") {
			return nil, workspaceError(fmt.Sprintf("workspace %s shadows the managed guest home /home/dev", workspace))
		}
	}
	if o.storage == "" {
		o.storage = strings.TrimSuffix(home, "/") + "/.local/state/siloai/scopes"
	}
	storage, err := primitives.Absolute(o.storage)
	if err != nil {
		return nil, err
	}
	if !o.isolated {
		resolved, err := primitives.ResolvePath(storage, false)
		if err != nil {
			return nil, err
		}
		if primitives.Overlaps(workspace, resolved) {
			return nil, workspaceError(fmt.Sprintf("workspace %s and the scoped state %s must not overlap", workspace, resolved))
		}
	} else {
		names = []string{}
	}
	scope := digest([]byte(jsonout.PythonASCII([]string{workspace, o.agent, o.identity})))
	stateHome := strings.TrimSuffix(storage, "/") + "/" + scope + "/home"
	configRoot := strings.TrimSuffix(storage, "/") + "/" + scope + "/config"
	if strings.ContainsAny(workspace+stateHome+configRoot, ":\n\r") {
		return nil, errors.New("scoped paths contain unsupported mount separators")
	}
	var gateway any
	if o.gateway != "" {
		gateway = o.gateway
	}
	result := map[string]any{"version": 1, "profile": "scoped", "project": workspace, "agent": o.agent, "identity": o.identity,
		"scope": scope, "state_root": storage, "state_home": stateHome, "config_root": configRoot, "env_names": names,
		"gh": o.gh == "true" && !o.isolated, "runtime": o.adapter, "isolated": o.isolated, "image": o.image, "harden": o.harden == "true",
		"network": o.network, "gateway_socket": gateway, "capabilities": caps, "required": required}
	result["fingerprint"] = digest([]byte(jsonout.PythonASCII(result)))
	return result, nil
}
