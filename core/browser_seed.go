package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"siloai/core/internal/config"
	"siloai/core/internal/jsonout"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

var (
	browserDevtoolsArgs  = []string{"-y", "chrome-devtools-mcp@1.13.0", "--browserUrl=" + browserCDPURL, "--no-performance-crux"}
	browserDevtoolsEnv   = map[string]any{"CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS": "1", "CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS": "1"}
	browserServerNames   = []string{"playwright", "chrome-devtools"}
	browserClaudeServers = map[string]any{
		"playwright":      map[string]any{"type": "http", "url": browserMCPURL},
		"chrome-devtools": map[string]any{"type": "stdio", "command": "npx", "args": browserDevtoolsArgs, "env": browserDevtoolsEnv},
	}
	browserPiServers = map[string]any{
		"playwright": map[string]any{"url": browserMCPURL, "description": "Playwright browser automation in the silo browser sidecar"},
		"chrome-devtools": map[string]any{"command": "npx", "args": browserDevtoolsArgs, "env": browserDevtoolsEnv, "timeout": 120,
			"description": "Chrome DevTools on the silo browser sidecar's Chromium"},
	}
	browserCodexServers = map[string]any{
		"playwright":      map[string]any{"url": browserMCPURL},
		"chrome-devtools": map[string]any{"command": "npx", "args": browserDevtoolsArgs, "env": browserDevtoolsEnv, "startup_timeout_sec": 120},
	}
)

func browserSeedDigest() string {
	document := map[string]any{"claude": browserClaudeServers, "pi": browserPiServers, "codex": browserCodexServers}
	return fmt.Sprintf("%x", sha256.Sum256([]byte(jsonout.PythonASCII(document))))
}

func treeProject(tree string) projecthome.Project {
	project, err := projecthome.ProjectFor(tree)
	if err != nil {
		return projecthome.InTreeProject(tree)
	}
	return project
}

func browserSeedStatePath(tree, home string) string {
	project := treeProject(tree)
	silo := project.SiloDir
	if home == project.Shared() {
		return filepath.Join(silo, "browser-mcp.applied")
	}
	return filepath.Join(silo, "browser-mcp-applied", filepath.Base(home))
}

type browserSeedState struct {
	Digest string   `json:"digest"`
	Home   string   `json:"home"`
	Files  []string `json:"files"`
}

func browserLoadSeedState(path, digest, home string) []string {
	raw, _, err := primitives.ReadFile(path, 4096)
	if err != nil {
		return nil
	}
	var state browserSeedState
	if home == "" || json.Unmarshal(raw, &state) != nil || state.Digest != digest || state.Home != home {
		return nil
	}
	return state.Files
}

func browserSeedMCP(tree, home string, dryRun bool) ([]string, error) {
	statePath := browserSeedStatePath(tree, home)
	digest := browserSeedDigest()
	var instance string
	if info, err := os.Stat(home); err == nil {
		stat := info.Sys().(*syscall.Stat_t)
		instance = fmt.Sprintf("%d:%d", stat.Dev, stat.Ino)
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	seeded := browserLoadSeedState(statePath, digest, instance)
	before := len(seeded)
	verb := "added"
	if dryRun {
		verb = "would add"
	}
	var report []string
	for _, configFile := range []struct {
		path    string
		servers map[string]any
	}{
		{".claude.json", browserClaudeServers},
		{".pi/agent/mcp.json", browserPiServers},
		{".codex/config.toml", nil},
	} {
		if slices.Contains(seeded, configFile.path) {
			continue
		}
		target := filepath.Join(home, filepath.FromSlash(configFile.path))
		var added []string
		var err error
		if configFile.servers == nil {
			added, err = browserMergeTOML(target, dryRun)
		} else {
			added, err = browserMergeJSON(target, configFile.servers, dryRun)
		}
		if err != nil {
			return nil, err
		}
		if added == nil {
			continue
		}
		seeded = append(seeded, configFile.path)
		if len(added) != 0 {
			report = append(report, fmt.Sprintf("%s browser MCP server(s) %s to %s", verb, strings.Join(added, ", "), target))
		}
	}
	// WHY: remember successful merges independently so repaired files are retried and user removals persist.
	if !dryRun && len(seeded) != before {
		slices.Sort(seeded)
		content, err := json.Marshal(browserSeedState{digest, instance, seeded})
		if err != nil {
			return nil, err
		}
		if err := primitives.AtomicWrite(statePath, append(content, '\n'), 0600, false); err != nil {
			return nil, err
		}
	}
	return report, nil
}

func browserMergeJSON(path string, servers map[string]any, dryRun bool) ([]string, error) {
	if primitives.IsSymlink(path) {
		projecthome.Warn(path + " is a symlink; leaving its MCP servers unchanged")
		return nil, nil
	}
	current := map[string]json.RawMessage{}
	existing := map[string]json.RawMessage{}
	mode := os.FileMode(0600)
	content, info, err := primitives.ReadFile(path, primitives.MaxFile)
	if err == nil {
		mode = info.Mode().Perm()
		if err := json.Unmarshal(content, &current); err != nil || !utf8.Valid(content) {
			projecthome.Warn(fmt.Sprintf("%s is not valid JSON; leaving its MCP servers unchanged", path))
			return nil, nil
		}
		raw, hasServers := current["mcpServers"]
		if current == nil || hasServers && (json.Unmarshal(raw, &existing) != nil || existing == nil) {
			projecthome.Warn(path + " has no mcpServers object; leaving it unchanged")
			return nil, nil
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	added := make([]string, 0, len(browserServerNames))
	for _, name := range browserServerNames {
		if _, ok := existing[name]; ok {
			continue
		}
		added = append(added, name)
		existing[name] = json.RawMessage(jsonout.PythonASCII(servers[name]))
	}
	if len(added) == 0 || dryRun {
		return added, nil
	}
	current["mcpServers"], err = json.Marshal(existing)
	if err != nil {
		return nil, err
	}
	var output bytes.Buffer
	encoder := json.NewEncoder(&output)
	encoder.SetEscapeHTML(false)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(current); err != nil {
		return nil, err
	}
	return added, primitives.AtomicWrite(path, output.Bytes(), mode, false)
}

func browserMergeTOML(path string, dryRun bool) ([]string, error) {
	if primitives.IsSymlink(path) {
		projecthome.Warn(path + " is a symlink; leaving its MCP servers unchanged")
		return nil, nil
	}
	mode := os.FileMode(0600)
	content, info, err := primitives.ReadFile(path, primitives.MaxFile)
	if err == nil {
		mode = info.Mode().Perm()
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	document, err := config.DecodeTOML(content)
	if err != nil {
		projecthome.Warn(fmt.Sprintf("%s is not valid TOML (%v); leaving its MCP servers unchanged", path, err))
		return nil, nil
	}
	existing, ok := document["mcp_servers"].(map[string]any)
	if _, exists := document["mcp_servers"]; exists && !ok {
		projecthome.Warn(path + ": mcp_servers is not a table; leaving it unchanged")
		return nil, nil
	}
	text := string(content)
	if text != "" && !strings.HasSuffix(text, "\n") {
		text += "\n"
	}
	tables := map[string]string{
		"playwright": "url = " + jsonout.PythonASCII(browserMCPURL) + "\n",
		// WHY: the initial npx download can exceed Codex's default MCP startup timeout.
		"chrome-devtools": "command = \"npx\"\nargs = " + jsonout.PythonASCII(browserDevtoolsArgs) + "\n" +
			"env = { CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS = \"1\", CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS = \"1\" }\n" +
			"startup_timeout_sec = 120\n",
	}
	added := make([]string, 0, len(browserServerNames))
	for _, name := range browserServerNames {
		if _, ok := existing[name]; !ok {
			added = append(added, name)
			text += "\n[mcp_servers." + name + "]\n" + tables[name]
		}
	}
	if len(added) == 0 {
		return added, nil
	}
	parsed, err := config.DecodeTOML([]byte(text))
	if err != nil {
		projecthome.Warn(fmt.Sprintf("%s: appending the MCP servers would not parse (%v); leaving it unchanged", path, err))
		return nil, nil
	}
	merged, _ := parsed["mcp_servers"].(map[string]any)
	for _, name := range added {
		if jsonout.PythonASCII(merged[name]) != jsonout.PythonASCII(browserCodexServers[name]) {
			projecthome.Warn(path + ": appended MCP servers did not round-trip; leaving it unchanged")
			return nil, nil
		}
	}
	if dryRun {
		return added, nil
	}
	if info == nil {
		created, err := primitives.CreateNew(path, []byte(text), mode)
		if err == nil && !created {
			return nil, nil
		}
		return added, err
	}
	return added, primitives.AtomicWrite(path, []byte(text), mode, false)
}

func (b browserSidecar) stampPath() string {
	return filepath.Join(treeProject(b.tree).SiloDir, "browser-ready.json")
}

func browserStampFields(state *browserContainer) map[string]any {
	return map[string]any{
		"version": float64(1), "id": state.ID, "started": state.State.StartedAt,
		"pid": state.State.Pid, "image": state.Image,
		"probe": fmt.Sprintf("%x", sha256.Sum256([]byte(browserProbe))),
	}
}

func (b browserSidecar) readyStampValid(state *browserContainer, now time.Time) bool {
	raw, info, err := primitives.ReadFile(b.stampPath(), 4096)
	if err != nil || !primitives.Owned(info) || info.Mode().Perm()&0077 != 0 {
		return false
	}
	var stamp map[string]any
	if err := json.Unmarshal(raw, &stamp); err != nil {
		return false
	}
	written, ok := stamp["time"].(float64)
	age := float64(now.UnixNano())/float64(time.Second) - written
	delete(stamp, "time")
	started, _ := state.State.StartedAt.(string)
	pid, _ := state.State.Pid.(float64)
	return ok && age >= 0 && age < 900 && state.ID != "" && started != "" && pid != 0 &&
		reflect.DeepEqual(stamp, browserStampFields(state))
}

func (b browserSidecar) writeReadyStamp(state *browserContainer) error {
	stamp := browserStampFields(state)
	stamp["time"] = float64(time.Now().UnixNano()) / float64(time.Second)
	return primitives.AtomicWrite(b.stampPath(), []byte(jsonout.PythonASCII(stamp)+"\n"), 0600, false)
}

func (b browserSidecar) clearReadyStamp() error {
	err := os.Remove(b.stampPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}
