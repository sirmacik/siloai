package primitives

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

func AtomicWrite(path string, content []byte, mode os.FileMode, privateParent bool) error {
	dir, name, err := SplitFile(path)
	if err != nil {
		return err
	}
	parent, err := Directory(dir, true, privateParent)
	if err != nil {
		return err
	}
	defer parent.Close()
	return AtomicWriteAt(parent, name, content, mode)
}

func AtomicWriteAt(parent *os.Root, name string, content []byte, mode os.FileMode) error {
	if err := checkName(name); err != nil {
		return err
	}
	temp, err := writeTemporary(parent, content, mode)
	if err != nil {
		return err
	}
	defer parent.Remove(temp)
	return parent.Rename(temp, name)
}

func CreateNew(path string, content []byte, mode os.FileMode) (bool, error) {
	dir, name, err := SplitFile(path)
	if err != nil {
		return false, err
	}
	if err := checkName(name); err != nil {
		return false, err
	}
	parent, err := Directory(dir, true, false)
	if err != nil {
		return false, err
	}
	defer parent.Close()
	temp, err := writeTemporary(parent, content, mode)
	if err != nil {
		return false, err
	}
	defer parent.Remove(temp)
	err = parent.Link(temp, name)
	if errors.Is(err, os.ErrExist) {
		return false, nil
	}
	return err == nil, err
}

func checkName(name string) error {
	if !NormalizedRelative(name) || filepath.Base(name) != name {
		return errors.New("expected a single file name")
	}
	return nil
}

func writeTemporary(parent *os.Root, content []byte, mode os.FileMode) (string, error) {
	var random [12]byte
	rand.Read(random[:])
	name := ".silo-" + hex.EncodeToString(random[:])
	file, err := parent.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return "", err
	}
	_, err = file.Write(content)
	if err == nil {
		err = file.Chmod(mode)
	}
	closeErr := file.Close()
	if err := errors.Join(err, closeErr); err != nil {
		parent.Remove(name)
		return "", err
	}
	return name, nil
}
