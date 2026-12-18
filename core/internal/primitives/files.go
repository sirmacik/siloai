package primitives

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

func Contains(parent, child string) bool {
	return parent == child || strings.HasPrefix(child, strings.TrimSuffix(parent, "/")+"/")
}

func Overlaps(a, b string) bool {
	return Contains(a, b) || Contains(b, a)
}

func Absolute(path string) (string, error) {
	if !filepath.IsAbs(path) {
		cwd, err := os.Getwd()
		if err != nil {
			return "", err
		}
		path = cwd + "/" + path
	}
	parts := strings.FieldsFunc(path, func(c rune) bool { return c == '/' })
	kept := parts[:0]
	for _, part := range parts {
		if part != "." {
			kept = append(kept, part)
		}
	}
	return "/" + strings.Join(kept, "/"), nil
}

func ResolvePath(path string, strict bool) (string, error) {
	path, err := Absolute(path)
	if err != nil {
		return "", err
	}
	if strict {
		return filepath.EvalSymlinks(path)
	}
	resolved := "/"
	parts := strings.Split(path[1:], "/")
	links := 0
	for len(parts) != 0 {
		part := parts[0]
		parts = parts[1:]
		switch part {
		case "", ".":
			continue
		case "..":
			resolved = filepath.Dir(resolved)
			continue
		}
		next := filepath.Join(resolved, part)
		target, err := os.Readlink(next)
		if err != nil {
			resolved = next
			continue
		}
		links++
		if links > 40 {
			return "", fmt.Errorf("symlink loop resolving %s", path)
		}
		if filepath.IsAbs(target) {
			resolved = "/"
		}
		parts = append(strings.Split(target, "/"), parts...)
	}
	return resolved, nil
}

func Owned(info os.FileInfo) bool {
	return int(info.Sys().(*syscall.Stat_t).Uid) == os.Getuid()
}

func regularUnlinked(info os.FileInfo) bool {
	return info.Mode().IsRegular() && info.Sys().(*syscall.Stat_t).Nlink == 1
}

func Directory(path string, create, private bool) (*os.Root, error) {
	path, err := Absolute(path)
	if err != nil {
		return nil, err
	}
	root, err := os.OpenRoot("/")
	if err != nil {
		return nil, err
	}
	parents := []*os.Root{root}
	defer func() {
		for _, parent := range parents {
			parent.Close()
		}
	}()
	for _, part := range strings.Split(strings.TrimPrefix(path, "/"), "/") {
		if part == "" {
			continue
		}
		if part == ".." {
			if len(parents) > 1 {
				root.Close()
				parents = parents[:len(parents)-1]
				root = parents[len(parents)-1]
			}
			continue
		}
		child, err := openDirectory(root, part, create)
		if err != nil {
			return nil, err
		}
		root = child
		parents = append(parents, root)
	}
	info, err := root.Stat(".")
	if err == nil && private && (!Owned(info) || info.Mode().Perm()&0077 != 0) {
		err = errors.New("managed state directory must be owned by the caller and mode 0700")
	}
	if err != nil {
		return nil, err
	}
	parents = parents[:len(parents)-1]
	return root, nil
}

func openDirectory(parent *os.Root, name string, create bool) (*os.Root, error) {
	if err := checkName(name); err != nil {
		return nil, err
	}
	if create {
		if err := parent.Mkdir(name, 0700); err != nil && !errors.Is(err, os.ErrExist) {
			return nil, err
		}
	}
	before, err := parent.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !before.IsDir() {
		return nil, fmt.Errorf("%s must be a real directory, not a symlink", filepath.Join(parent.Name(), name))
	}
	// WHY: an intermediate component is opened as a directory even if the entry changes after Lstat.
	child, err := parent.OpenRoot(name + "/.")
	if err != nil {
		return nil, err
	}
	// WARN: Root follows confined links. Verify the opened directory matches the no-follow stat.
	after, err := child.Stat(".")
	if err != nil || !os.SameFile(before, after) {
		child.Close()
		return nil, fmt.Errorf("directory changed while opening %s", name)
	}
	return child, nil
}

func OpenRegular(parent *os.Root, name string, flags int) (*os.File, os.FileInfo, error) {
	if err := checkName(name); err != nil {
		return nil, nil, err
	}
	if flags&^(os.O_WRONLY|os.O_RDWR|os.O_CREATE) != 0 {
		return nil, nil, errors.New("unsupported regular-file open flags")
	}
	before, err := parent.Lstat(name)
	if errors.Is(err, os.ErrNotExist) && flags&os.O_CREATE != 0 {
		file, createErr := parent.OpenFile(name, flags|os.O_EXCL|unix.O_NOFOLLOW, 0600)
		if !errors.Is(createErr, os.ErrExist) {
			if createErr != nil {
				return nil, nil, createErr
			}
			info, statErr := file.Stat()
			if statErr != nil || !regularUnlinked(info) {
				file.Close()
				return nil, nil, fmt.Errorf("unsafe config mount target: %s", name)
			}
			return file, info, nil
		}
		before, err = parent.Lstat(name)
	}
	if err != nil {
		return nil, nil, err
	}
	if !regularUnlinked(before) {
		return nil, nil, errors.New("state/config input must be a regular file without hard links")
	}
	file, err := parent.OpenFile(name, flags&^os.O_CREATE|unix.O_NONBLOCK|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, nil, err
	}
	info, err := file.Stat()
	if err != nil || !os.SameFile(before, info) || !regularUnlinked(info) {
		file.Close()
		return nil, nil, fmt.Errorf("unsafe state/config input: %s", name)
	}
	return file, info, nil
}

func ReadFile(path string, limit int64) ([]byte, os.FileInfo, error) {
	if limit < 0 {
		return nil, nil, errors.New("invalid size limit")
	}
	dir, name, err := SplitFile(path)
	if err != nil {
		return nil, nil, err
	}
	parent, err := Directory(dir, false, false)
	if err != nil {
		return nil, nil, err
	}
	defer parent.Close()
	file, info, err := OpenRegular(parent, name, os.O_RDONLY)
	if err != nil {
		return nil, nil, err
	}
	defer file.Close()
	if info.Size() > limit {
		return nil, nil, errors.New("state/config input exceeds size limit")
	}
	data, err := io.ReadAll(io.LimitReader(file, min(limit, 1<<63-2)+1))
	if int64(len(data)) > limit {
		return nil, nil, errors.New("state/config input exceeds size limit")
	}
	return data, info, err
}
func SplitFile(path string) (string, string, error) {
	parent, name := filepath.Split(path)
	if name == "" {
		return "", "", errors.New("path must name a file")
	}
	if parent != "/" {
		parent = strings.TrimSuffix(parent, "/")
	}
	return parent, name, nil
}

func Parent(path string) string {
	parent, _ := filepath.Split(path)
	if parent == "/" {
		return parent
	}
	return strings.TrimSuffix(parent, "/")
}

const MaxFile = 16 * 1024 * 1024

func NormalizedRelative(value string) bool {
	return value != "" && value != "." && !filepath.IsAbs(value) &&
		filepath.Clean(value) == value && value != ".." && !strings.HasPrefix(value, "../")
}

func CheckPrivate(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if !Owned(info) || info.Mode().Perm()&0022 != 0 {
		return fmt.Errorf("%s must be owned by you and not writable by group/others (chmod go-w %s)", path, path)
	}
	return nil
}

func IsSymlink(p string) bool {
	info, err := os.Lstat(p)
	return err == nil && info.Mode()&os.ModeSymlink != 0
}

func MatchCase(pattern, name string) bool {
	matched, err := path.Match(pattern, name)
	return err == nil && matched
}

func GitRevParse(dir string, args ...string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmdArgs := append([]string{"-C", dir, "rev-parse"}, args...)
	cmd := exec.CommandContext(ctx, "git", cmdArgs...)
	var env []string
	for _, entry := range os.Environ() {
		if !strings.HasPrefix(entry, "GIT_") {
			env = append(env, entry)
		}
	}
	cmd.Env = env
	var out bytes.Buffer
	cmd.Stdout = &out
	if err := cmd.Run(); err != nil {
		return ""
	}
	return strings.TrimSpace(out.String())
}
