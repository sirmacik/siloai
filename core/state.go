package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

func prepareState(args []string) error {
	var home, config, project, source, target, destination string
	adapter := "podman"
	var dry bool
	if err := parseOptions("state_store prepare", args, map[string]*string{
		"home": &home, "config": &config, "runtime": &adapter, "project": &project,
		"source": &source, "target": &target, "destination": &destination,
	}, map[string]*bool{"dry-run": &dry}, "home", "config"); err != nil {
		return err
	}
	mounts, err := prepare(home, config, adapter, dry)
	if err != nil {
		return fmt.Errorf("siloai: scoped state: %w", err)
	}
	fmt.Println(strings.Join(mounts, "\n"))
	return nil
}

func prepare(home, config, adapter string, dry bool) ([]string, error) {
	home, config, err := stateLayout(home, config, !dry)
	if err != nil {
		return nil, err
	}
	targets, err := configImports(config)
	if err != nil {
		return nil, err
	}
	if adapter == "vm" && len(targets) > 0 {
		return nil, errors.New("read-only trusted config imports are not yet supported by the VM adapter")
	}
	if !dry {
		for _, relative := range []string{".config/llm/templates", ".local/share", ".local/state", ".cache"} {
			root, err := primitives.Directory(home+"/"+relative, true, true)
			if err != nil {
				return nil, err
			}
			root.Close()
		}
	}
	mounts := make([]string, 0, len(targets))
	for _, target := range targets {
		if !dry {
			parent, err := primitives.Directory(primitives.Parent(home+"/"+target), true, false)
			if err != nil {
				return nil, err
			}
			file, _, err := primitives.OpenRegular(parent, filepath.Base(target), os.O_WRONLY|os.O_CREATE)
			parent.Close()
			if err != nil {
				return nil, fmt.Errorf("unsafe config mount target: %w", err)
			}
			file.Close()
		}
		mounts = append(mounts, config+"/files/"+target+":/home/dev/"+target+":ro")
	}
	return mounts, nil
}

func stateLayout(home, config string, create bool) (string, string, error) {
	home, err := primitives.Absolute(home)
	if err != nil {
		return "", "", err
	}
	config, err = primitives.Absolute(config)
	if err != nil {
		return "", "", err
	}
	scope := primitives.Parent(home)
	if filepath.Base(home) != "home" || filepath.Base(config) != "config" || scope != primitives.Parent(config) {
		return "", "", errors.New("invalid scoped store layout")
	}
	storage := primitives.Parent(scope)
	if storage == "" {
		storage = "/"
	}
	for _, path := range []string{storage, scope, home, config} {
		if !create {
			if _, err := os.Lstat(path); errors.Is(err, os.ErrNotExist) {
				continue
			}
		}
		root, err := primitives.Directory(path, create, true)
		if err != nil {
			return "", "", err
		}
		root.Close()
	}
	return home, config, nil
}

func configTarget(target string) error {
	if !primitives.NormalizedRelative(target) {
		return errors.New("config target must be a normalized home-relative file path")
	}
	if strings.ContainsAny(target, ":\n\r") {
		return errors.New("config target contains unsupported separators")
	}
	first, _, _ := strings.Cut(target, "/")
	if slices.Contains(trusted.CredentialDirs, first) ||
		(slices.Contains(trusted.LoginFileNames, filepath.Base(target)) || slices.Contains(trusted.HistoryFileNames, filepath.Base(target))) {
		return errors.New("use explicit auth grants, not trusted-config import, for credentials/history")
	}
	return nil
}

func configImports(config string) ([]string, error) {
	targets, _, err := configEntries(config)
	return targets, err
}

func configEntries(config string) ([]string, map[string]string, error) {
	manifest := config + "/imports.json"
	if _, err := os.Lstat(manifest); errors.Is(err, os.ErrNotExist) {
		return nil, map[string]string{}, nil
	}
	data, _, err := primitives.ReadFile(manifest, primitives.MaxFile)
	if err != nil {
		return nil, nil, err
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	token, err := dec.Token()
	if err != nil || token != json.Delim('{') {
		return nil, nil, errors.New("invalid config manifest")
	}
	var targets []string
	entries := map[string]string{}
	for dec.More() {
		token, err := dec.Token()
		if err != nil {
			return nil, nil, err
		}
		target := token.(string)
		var checksum string
		if err := dec.Decode(&checksum); err != nil {
			return nil, nil, err
		}
		if _, exists := entries[target]; !exists {
			targets = append(targets, target)
		}
		entries[target] = checksum
	}
	if _, err := dec.Token(); err != nil {
		return nil, nil, err
	}
	if _, err := dec.Token(); err != io.EOF || len(targets) > 1000 {
		return nil, nil, errors.New("invalid config manifest")
	}
	for _, target := range targets {
		if err := configTarget(target); err != nil {
			return nil, nil, err
		}
		for previous := range entries {
			if target != previous && primitives.Overlaps(target, previous) {
				return nil, nil, errors.New("config import targets overlap")
			}
		}
		content, _, err := primitives.ReadFile(config+"/files/"+target, primitives.MaxFile)
		if err != nil {
			return nil, nil, err
		}
		if digest(content) != entries[target] {
			return nil, nil, errors.New("imported config does not match its recorded digest")
		}
	}
	return targets, entries, nil
}
