package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"

	"siloai/core/internal/primitives"
)

var (
	keyringAttrPattern = regexp.MustCompile(`^[A-Za-z0-9_.][A-Za-z0-9_.-]*$`)
	keyringTimeout     = 15 * time.Second
	secretFileLimit    = int64(1 << 20)
)

type keyringEntry struct {
	name  string
	attrs []string
}

type secretSource struct {
	name, source string
}

// reservedName reports whether an environment name may never be granted to a workload.
func reservedName(name string) bool {
	return slices.Contains(reservedEnv, name) || strings.HasPrefix(name, "SILOAI_") || strings.HasPrefix(name, "BASH_FUNC_") ||
		strings.HasPrefix(name, "LD_") || strings.HasPrefix(name, "DYLD_") || strings.HasPrefix(name, "XDG_")
}

func checkSecretName(name string) error {
	if !envPattern.MatchString(name) {
		return errors.New("invalid variable name")
	}
	if reservedName(name) {
		return fmt.Errorf("reserved variable: %s", name)
	}
	return nil
}

func expandHome(path, home string) string {
	switch {
	case path == "~":
		return home
	case strings.HasPrefix(path, "~/"):
		return strings.TrimSuffix(home, "/") + path[1:]
	}
	return path
}

// openSecretFile opens a data_env_file after the fail-closed checks. WHY: the checks run on the opened
// descriptor (O_NOFOLLOW, then fstat), so a path swapped after the check cannot widen the grant.
func openSecretFile(path, home, project string) (*os.File, error) {
	path = expandHome(path, home)
	if !filepath.IsAbs(path) {
		return nil, errors.New("data_env_file must be an absolute path or start with ~/")
	}
	abs, err := primitives.Absolute(path)
	if err != nil {
		return nil, err
	}
	parent, err := primitives.ResolvePath(filepath.Dir(abs), false)
	if err != nil {
		return nil, err
	}
	real := filepath.Join(parent, filepath.Base(abs))
	if project != "" {
		workspace, err := primitives.ResolvePath(project, false)
		if err != nil {
			return nil, err
		}
		if primitives.Contains(workspace, real) {
			return nil, fmt.Errorf("data_env_file %s is inside the workspace %s", real, workspace)
		}
	}
	fd, err := syscall.Open(real, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC|syscall.O_NONBLOCK, 0)
	if err != nil {
		switch {
		case errors.Is(err, syscall.ELOOP):
			return nil, fmt.Errorf("data_env_file %s is a symlink", real)
		case errors.Is(err, os.ErrNotExist):
			return nil, fmt.Errorf("data_env_file %s does not exist", real)
		}
		return nil, fmt.Errorf("data_env_file %s: %w", real, err)
	}
	file := os.NewFile(uintptr(fd), real)
	info, err := file.Stat()
	if err != nil {
		file.Close()
		return nil, err
	}
	stat, _ := info.Sys().(*syscall.Stat_t)
	switch {
	case !info.Mode().IsRegular():
		file.Close()
		return nil, fmt.Errorf("data_env_file %s is not a regular file", real)
	case stat == nil || int(stat.Uid) != os.Getuid():
		file.Close()
		return nil, fmt.Errorf("data_env_file %s is not owned by the current user", real)
	case info.Mode().Perm()&0o077 != 0:
		file.Close()
		return nil, fmt.Errorf("data_env_file %s has mode %04o; it must be 0600 (no group or other access)", real, info.Mode().Perm())
	case info.Size() > secretFileLimit:
		file.Close()
		return nil, fmt.Errorf("data_env_file %s is larger than %d bytes", real, secretFileLimit)
	}
	return file, nil
}

// parseSecretFile reads strict KEY=VALUE lines. Errors name a line number or variable, never a value.
func parseSecretFile(file io.Reader) (map[string]string, []string, error) {
	values := map[string]string{}
	var order []string
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 64*1024), 1<<20)
	for number := 1; scanner.Scan(); number++ {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		name, value, found := strings.Cut(line, "=")
		if !found {
			return nil, nil, fmt.Errorf("data_env_file line %d: expected KEY=VALUE", number)
		}
		if err := checkSecretName(name); err != nil {
			return nil, nil, fmt.Errorf("data_env_file line %d: %w", number, err)
		}
		if len(value) > 0 && (value[0] == '"' || value[0] == '\'') {
			if len(value) < 2 || value[len(value)-1] != value[0] {
				return nil, nil, fmt.Errorf("data_env_file line %d: unterminated quote", number)
			}
			value = value[1 : len(value)-1]
		} else {
			value = strings.TrimSpace(value)
		}
		if strings.ContainsRune(value, 0) {
			return nil, nil, fmt.Errorf("data_env_file line %d: NUL in value", number)
		}
		if _, dup := values[name]; dup {
			return nil, nil, fmt.Errorf("data_env_file line %d: duplicate variable %s", number, name)
		}
		values[name] = value
		order = append(order, name)
	}
	if err := scanner.Err(); err != nil {
		return nil, nil, fmt.Errorf("data_env_file: %w", err)
	}
	return values, order, nil
}

func loadSecretFile(path, home, project string) (map[string]string, []string, error) {
	file, err := openSecretFile(path, home, project)
	if err != nil {
		return nil, nil, err
	}
	defer file.Close()
	return parseSecretFile(file)
}

func parseKeyring(spec string) ([]keyringEntry, error) {
	var entries []keyringEntry
	seen := map[string]bool{}
	for _, item := range strings.FieldsFunc(spec, func(r rune) bool { return r == ';' || r == ' ' || r == '\t' || r == '\n' }) {
		name, rest, found := strings.Cut(item, "=")
		if !found || rest == "" {
			return nil, fmt.Errorf("data_keyring entry %q: expected VAR=key:value,key:value", name)
		}
		if err := checkSecretName(name); err != nil {
			return nil, fmt.Errorf("data_keyring: %w", err)
		}
		if seen[name] {
			return nil, fmt.Errorf("data_keyring: duplicate variable %s", name)
		}
		seen[name] = true
		entry := keyringEntry{name: name}
		for _, pair := range strings.Split(rest, ",") {
			key, value, ok := strings.Cut(pair, ":")
			if !ok || !keyringAttrPattern.MatchString(key) || value == "" || strings.HasPrefix(value, "-") {
				return nil, fmt.Errorf("data_keyring %s: attributes must be key:value pairs", name)
			}
			entry.attrs = append(entry.attrs, key, value)
		}
		entries = append(entries, entry)
	}
	return entries, nil
}

// lookupKeyring runs secret-tool directly (no shell). WHY: the attributes travel as argv, but the secret
// only comes back on stdout, so no value reaches a command line.
func lookupKeyring(entry keyringEntry) (string, error) {
	tool, err := exec.LookPath("secret-tool")
	if err != nil {
		return "", errors.New("secret-tool is not installed")
	}
	ctx, cancel := context.WithTimeout(context.Background(), keyringTimeout)
	defer cancel()
	command := exec.CommandContext(ctx, tool, append([]string{"lookup"}, entry.attrs...)...)
	var out bytes.Buffer
	command.Stdout = &out
	if err := command.Run(); err != nil {
		return "", errors.New("keyring lookup failed or found no entry")
	}
	value := strings.TrimSuffix(out.String(), "\n")
	if value == "" {
		return "", errors.New("keyring entry is empty")
	}
	if strings.ContainsRune(value, 0) {
		return "", errors.New("keyring entry contains a NUL byte")
	}
	return value, nil
}

type secretOptions struct {
	home, project, envFile, keyring, names string
}

// sources lists the granted names with the source that wins: data_env_file over data_keyring.
func (o secretOptions) sources() ([]secretSource, map[string]string, []keyringEntry, error) {
	var found []secretSource
	var values map[string]string
	var entries []keyringEntry
	taken := map[string]bool{}
	if o.envFile != "" {
		var order []string
		var err error
		values, order, err = loadSecretFile(o.envFile, o.home, o.project)
		if err != nil {
			return nil, nil, nil, err
		}
		for _, name := range order {
			found = append(found, secretSource{name, "file"})
			taken[name] = true
		}
	}
	entries, err := parseKeyring(o.keyring)
	if err != nil {
		return nil, nil, nil, err
	}
	for _, entry := range entries {
		if !taken[entry.name] {
			found = append(found, secretSource{entry.name, "keyring"})
		}
	}
	slices.SortFunc(found, func(a, b secretSource) int { return strings.Compare(a.name, b.name) })
	return found, values, entries, nil
}

// runSecrets: `list` prints "NAME<TAB>source" lines (validation only, no value read and no keyring call);
// `resolve` prints NUL-terminated NAME and VALUE records for the requested --names, then a "." record; a reader that never sees it must treat the lookup as failed.
func runSecrets(args []string) error {
	if len(args) == 0 || (args[0] != "list" && args[0] != "resolve") {
		return errors.New("usage: silo-core secrets {list,resolve} --home HOME [--project PROJECT] [--env-file PATH] [--keyring SPEC] [--names NAMES]")
	}
	o := secretOptions{}
	if err := parseOptions("secrets", args[1:], map[string]*string{"home": &o.home, "project": &o.project,
		"env-file": &o.envFile, "keyring": &o.keyring, "names": &o.names}, nil, "home"); err != nil {
		return err
	}
	found, values, entries, err := o.sources()
	if err != nil {
		return fmt.Errorf("siloai: secrets: %w", err)
	}
	if args[0] == "list" {
		for _, item := range found {
			fmt.Printf("%s\t%s\n", item.name, item.source)
		}
		return nil
	}
	wanted := sortedWords(o.names)
	var out bytes.Buffer
	for _, item := range found {
		if !slices.Contains(wanted, item.name) {
			continue
		}
		switch item.source {
		case "file":
			fmt.Fprintf(&out, "%s\x00%s\x00", item.name, values[item.name])
		case "keyring":
			for _, entry := range entries {
				if entry.name != item.name {
					continue
				}
				value, err := lookupKeyring(entry)
				if err != nil {
					fmt.Fprintf(os.Stderr, "siloai: data_keyring: %s skipped: %v\n", item.name, err)
					break
				}
				fmt.Fprintf(&out, "%s\x00%s\x00", item.name, value)
			}
		}
	}
	out.WriteString(".\x00")
	_, err = os.Stdout.Write(out.Bytes())
	return err
}
