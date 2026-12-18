package trusted

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"golang.org/x/sys/unix"
	"siloai/core/internal/primitives"
)

var homeCaches = strings.Fields(".cache .npm/_cacache .npm/_npx .npm/_logs .local/share/uv .local/share/pnpm .bun/install/cache .cargo/registry .cargo/git go/pkg/mod")
var browserFamilies = [][]string{
	{"Local State", "Cookies", "Cookies-journal", "Login Data", "Login Data-journal", "Web Data", "History", "Preferences", "Secure Preferences", "Network Persistent State", "TransportSecurity"},
	{"cert9.db", "key4.db", "places.sqlite", "cookies.sqlite", "logins.json", "formhistory.sqlite", "prefs.js", "times.json", "compatibility.ini"},
}
var browserStores = []string{"Local State", "Cookies", "Login Data", "Web Data", "cert9.db", "key4.db", "places.sqlite", "cookies.sqlite", "logins.json", "prefs.js"}

func browserProfile(files, dirs []string) bool {
	if slices.Contains(files, "Local State") {
		for _, name := range dirs {
			if name == "Default" || strings.HasPrefix(name, "Profile ") {
				return true
			}
		}
	}
	for _, family := range browserFamilies {
		count, store := 0, false
		for _, name := range family {
			if slices.Contains(files, name) {
				count++
				store = store || slices.Contains(browserStores, name)
			}
		}
		if count >= 2 && store {
			return true
		}
	}
	return false
}

func scanTree(root, start string, skip []string, cache bool) ([]string, error) {
	const cacheMaxEntries = 1_000_000
	anchor, err := os.OpenRoot(root)
	if err != nil {
		if cache {
			return []string{start}, nil
		}
		return nil, nil
	}
	defer anchor.Close()
	stack, masks := []string{start}, []string{}
	count := 0
	for len(stack) > 0 {
		rel := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		name := rel
		if name == "" {
			name = "."
		}
		entries, err := readDirectory(anchor, name)
		if err != nil {
			if cache {
				masks = append(masks, rel)
			}
			continue
		}
		count += len(entries)
		if cache && count > cacheMaxEntries {
			return []string{start}, nil
		}
		var files, dirs []string
		special := false
		for _, entry := range entries {
			name := entry.Name()
			if entry.IsDir() {
				dirs = append(dirs, name)
				child := filepath.Join(rel, name)
				if !slices.Contains(skip, child) {
					stack = append(stack, child)
				}
			} else {
				files = append(files, name)
				special = special || (!entry.Type().IsRegular() && entry.Type()&os.ModeSymlink == 0)
			}
		}
		browser := browserProfile(files, dirs)
		if cache {
			if special || browser {
				masks = append(masks, rel)
			}
		} else if special {
			return nil, errors.New("socket, pipe or device in workload input; select a clean project/state")
		} else if browser {
			return nil, errors.New("private browser profile in workload input")
		}
	}
	return masks, nil
}

func readDirectory(root *os.Root, name string) ([]os.DirEntry, error) {
	if name != "." && !primitives.NormalizedRelative(name) {
		return nil, fmt.Errorf("expected a normalized directory name: %q", name)
	}
	before, err := root.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !before.IsDir() {
		return nil, fmt.Errorf("%s must be a real directory", name)
	}
	file, err := root.OpenFile(name, unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	after, err := file.Stat()
	if err != nil || !os.SameFile(before, after) {
		return nil, fmt.Errorf("directory changed while opening %s", name)
	}
	entries, err := file.ReadDir(-1)
	slices.SortFunc(entries, func(a, b os.DirEntry) int { return strings.Compare(a.Name(), b.Name()) })
	return entries, err
}

func ValidatePolicy(path, project string, followLink bool) error {
	if path == "" {
		return nil
	}
	if _, _, err := primitives.SplitFile(path); err != nil {
		return err
	}
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	project, err = primitives.ResolvePath(project, false)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		if !followLink {
			return errors.New("policy file must not be a symlink")
		}
		if !primitives.Owned(info) {
			return errors.New("policy link must be owned by caller")
		}
		parent, err := primitives.ResolvePath(primitives.Parent(path), false)
		if err != nil {
			return err
		}
		if primitives.Contains(project, filepath.Join(parent, filepath.Base(path))) {
			return errors.New("policy must be outside writable project")
		}
		path, err = primitives.ResolvePath(path, true)
		if err != nil {
			return err
		}
	}
	data, info, err := primitives.ReadFile(path, 1024*1024)
	if err != nil {
		return err
	}
	if !primitives.Owned(info) || info.Mode().Perm()&0022 != 0 {
		return fmt.Errorf("policy file %s must be owned by caller and not group/world writable", path)
	}
	resolved, err := primitives.ResolvePath(path, false)
	if err != nil {
		return err
	}
	if primitives.Contains(project, resolved) {
		return errors.New("policy must be outside writable project")
	}
	if bytes.IndexByte(data, 0) >= 0 {
		return errors.New("invalid policy file")
	}
	return nil
}

func CheckInputs(policy, project, home, config string) ([]string, error) {
	if err := ValidatePolicy(policy, project, true); err != nil {
		return nil, err
	}
	caches := homeCaches
	if home == project {
		caches = nil
	}
	for _, tree := range []struct {
		path string
		skip []string
	}{
		{project, nil}, {home, caches}, {config, nil},
	} {
		if err := ValidateTree(tree.path, tree.skip); err != nil {
			return nil, err
		}
	}
	if caches == nil {
		return []string{}, nil
	}
	return CacheMasks(home)
}

func ValidateTree(root string, skip []string) error {
	_, err := scanTree(root, "", skip, false)
	return err
}

func CacheMasks(home string) ([]string, error) {
	masks := []string{}
	for _, cache := range homeCaches {
		info, err := os.Lstat(home + "/" + cache)
		if err != nil || !info.IsDir() {
			continue
		}
		found, err := scanTree(home, cache, nil, true)
		if err != nil {
			return nil, err
		}
		masks = append(masks, found...)
	}
	slices.Sort(masks)
	roots := []string{}
	rootSet := make(map[string]bool)
	for _, mask := range slices.Compact(masks) {
		covered := false
		for parent := filepath.Dir(mask); parent != "."; parent = filepath.Dir(parent) {
			if rootSet[parent] {
				covered = true
				break
			}
		}
		if covered {
			continue
		}
		if strings.ContainsAny(mask, ":,\n\r\x00") {
			return nil, fmt.Errorf("cache path %q cannot be masked; remove it", mask)
		}
		roots = append(roots, mask)
		rootSet[mask] = true
	}
	return roots, nil
}

func ValidGateway(path, project, home string) bool {
	if !strings.HasPrefix(path, "/") || strings.ContainsAny(path, ":\n\r") {
		return false
	}
	canonical, err := primitives.ResolvePath(path, true)
	if err != nil || canonical != path {
		return false
	}
	for _, workload := range []string{project, home} {
		resolved, err := primitives.ResolvePath(workload, false)
		if err != nil || primitives.Contains(resolved, path) {
			return false
		}
	}
	parent, err := primitives.Directory(filepath.Dir(path), false, true)
	if err != nil {
		return false
	}
	defer parent.Close()
	info, err := parent.Lstat(filepath.Base(path))
	return err == nil && info.Mode()&os.ModeSocket != 0 && primitives.Owned(info) && info.Mode().Perm()&0077 == 0
}
