package main

import (
	"archive/tar"
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
	"unicode"
)

const diskSector = 512

var seedNonce = regexp.MustCompile(`^[0-9a-f]{32}$`)

func runSeedDisk(args []string) error {
	err := seedDiskCommand(args)
	if err != nil {
		return fmt.Errorf("seed_disk: %w", err)
	}
	return nil
}

func seedDiskCommand(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: seed_disk build|list|detach")
	}
	switch args[0] {
	case "list":
		if len(args) != 2 {
			return errors.New("list requires a seed disk")
		}
		return listSeed(args[1], os.Stdout)
	case "build":
		parser := flag.NewFlagSet("seed_disk build", flag.ContinueOnError)
		out := parser.String("out", "", "")
		script := parser.String("script", "", "")
		nonce := parser.String("nonce", "", "")
		var files []string
		parser.Func("file", "", func(value string) error {
			files = append(files, value)
			return nil
		})
		if err := parser.Parse(args[1:]); err != nil {
			return err
		}
		if *out == "" || *script == "" || parser.NArg() != 0 {
			return errors.New("build requires --out and --script")
		}
		hasNonce := false
		parser.Visit(func(f *flag.Flag) { hasNonce = hasNonce || f.Name == "nonce" })
		if hasNonce && !seedNonce.MatchString(*nonce) {
			return errors.New("the launch nonce must be 32 lowercase hex digits")
		}
		return buildSeed(*out, *script, *nonce, files)
	case "detach":
		parser := flag.NewFlagSet("seed_disk detach", flag.ContinueOnError)
		socket := parser.String("qmp", "", "")
		device := parser.String("device", "", "")
		drive := parser.String("drive", "", "")
		image := parser.String("image", "", "")
		timeout := parser.Float64("timeout", 30, "")
		if err := parser.Parse(args[1:]); err != nil {
			return err
		}
		if *socket == "" || *device == "" || *drive == "" || *image == "" || parser.NArg() != 0 {
			return errors.New("detach requires --qmp, --device, --drive and --image")
		}
		if math.IsNaN(*timeout) || math.IsInf(*timeout, 0) || math.Abs(*timeout) >= float64(math.MaxInt64)/float64(time.Second) {
			return errors.New("invalid QMP timeout")
		}
		return detachSeed(*socket, *device, *drive, *image, time.Duration(*timeout*float64(time.Second)))
	default:
		return fmt.Errorf("unknown operation %q", args[0])
	}
}

func publishDiskFile(destination string, mode fs.FileMode, writeFile func(*os.File) error) error {
	file, err := os.CreateTemp(filepath.Dir(destination), ".disk-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	err = writeFile(file)
	if err == nil {
		err = file.Chmod(mode)
	}
	if err := errors.Join(err, file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), destination)
}

type seedInode struct {
	device uint64
	inode  uint64
}

func buildSeed(out, script, nonce string, copies []string) error {
	return publishDiskFile(out, 0600, func(file *os.File) error {
		writer := tar.NewWriter(file)
		if err := seedTarEntry(writer, script, "seed.sh", 0700, nil); err != nil {
			return err
		}
		if nonce != "" {
			if err := seedTarHeader(writer, &tar.Header{Name: "nonce", Mode: 0600, Size: int64(len(nonce))}); err != nil {
				return err
			}
			if _, err := io.WriteString(writer, nonce); err != nil {
				return err
			}
		}
		seen := map[seedInode]string{}
		for _, copySpec := range copies {
			index, source, ok := strings.Cut(copySpec, "=")
			if !ok || source == "" {
				return fmt.Errorf("--file needs N=SRC, not %q", copySpec)
			}
			if index == "" || strings.ContainsFunc(index, func(r rune) bool { return !unicode.IsDigit(r) }) {
				return fmt.Errorf("bad copy step %q", index)
			}
			name := filepath.Base(filepath.Clean(source))
			if name == "/" || name == "." || name == ".." {
				return fmt.Errorf("cannot copy %q", source)
			}
			prefix := "files/" + index
			// WARN: cp -a applies this directory's mode to the guest destination.
			if err := seedTarHeader(writer, &tar.Header{Name: prefix, Mode: 0755, Typeflag: tar.TypeDir}); err != nil {
				return err
			}
			err := filepath.WalkDir(source, func(file string, _ fs.DirEntry, walkErr error) error {
				if walkErr != nil {
					return walkErr
				}
				relative, err := filepath.Rel(source, file)
				if err != nil {
					return err
				}
				return seedTarEntry(writer, file, path.Join(prefix, name, relative), -1, seen)
			})
			if err != nil {
				return err
			}
		}
		if err := writer.Close(); err != nil {
			return err
		}
		size, err := file.Seek(0, io.SeekCurrent)
		if err != nil {
			return err
		}
		// WHY: Python tarfile pads to a whole 20-sector record, which QEMU can read as a raw disk.
		const record = 20 * diskSector
		return file.Truncate((size + record - 1) / record * record)
	})
}

func seedTarHeader(writer *tar.Writer, header *tar.Header) error {
	header.Uid, header.Gid = 0, 0
	header.Uname, header.Gname = "root", "root"
	header.Format = tar.FormatPAX
	return writer.WriteHeader(header)
}

func seedTarEntry(writer *tar.Writer, source, name string, mode int64, seen map[seedInode]string) error {
	info, err := os.Lstat(source)
	if err != nil {
		return err
	}
	if mode >= 0 && !info.Mode().IsRegular() {
		return errors.New("seed script must be a regular file")
	}
	if info.Mode()&os.ModeSocket != 0 {
		return nil
	}
	var link string
	if info.Mode()&os.ModeSymlink != 0 {
		link, err = os.Readlink(source)
		if err != nil {
			return err
		}
	}
	header, err := tar.FileInfoHeader(info, link)
	if err != nil {
		return err
	}
	header.Name = name
	if header.Typeflag == tar.TypeDir {
		header.Name += "/"
	}
	if mode >= 0 {
		header.Mode = mode
	}
	stat := info.Sys().(*syscall.Stat_t)
	if seen != nil && info.Mode().IsRegular() && stat.Nlink > 1 {
		key := seedInode{uint64(stat.Dev), stat.Ino}
		if previous := seen[key]; previous != "" && previous != name {
			header.Typeflag, header.Linkname, header.Size = tar.TypeLink, previous, 0
		} else {
			seen[key] = name
		}
	}
	if err := seedTarHeader(writer, header); err != nil || header.Typeflag != tar.TypeReg {
		return err
	}
	file, err := os.Open(source)
	if err != nil {
		return err
	}
	defer file.Close()
	_, err = io.CopyN(writer, file, header.Size)
	return err
}

func listSeed(path string, output io.Writer) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	reader := tar.NewReader(file)
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		mode := header.FileInfo().Mode()
		switch header.Typeflag {
		case tar.TypeDir, tar.TypeSymlink:
		default:
			mode &^= os.ModeType
		}
		prefix := "-"
		if mode.IsDir() {
			prefix = "d"
		} else if mode&os.ModeSymlink != 0 {
			prefix = "l"
		}
		permissions := []byte(mode.Perm().String()[1:])
		for _, bit := range []struct {
			flag         os.FileMode
			index        int
			noExec, exec byte
		}{{os.ModeSetuid, 2, 'S', 's'}, {os.ModeSetgid, 5, 'S', 's'}, {os.ModeSticky, 8, 'T', 't'}} {
			if mode&bit.flag != 0 {
				if permissions[bit.index] == 'x' {
					permissions[bit.index] = bit.exec
				} else {
					permissions[bit.index] = bit.noExec
				}
			}
		}
		if _, err := fmt.Fprintf(output, "%s%s %d:%d %s\n", prefix, permissions, header.Uid, header.Gid, strings.TrimSuffix(header.Name, "/")); err != nil {
			return err
		}
	}
}

type qmpReply struct {
	Greeting json.RawMessage `json:"QMP"`
	Result   json.RawMessage `json:"return"`
	Event    string          `json:"event"`
	Data     struct {
		Device string `json:"device"`
	} `json:"data"`
	Error *struct {
		Description string `json:"desc"`
	} `json:"error"`
}

type seedQMP struct {
	conn    net.Conn
	input   *bufio.Reader
	pending []byte
	deleted map[string]bool
}

func (q *seedQMP) read() (qmpReply, error) {
	var reply qmpReply
	const maxMessage = 8 << 20
	for {
		part, err := q.input.ReadSlice('\n')
		if len(q.pending)+len(part) > maxMessage {
			return reply, errors.New("QMP message exceeds size limit")
		}
		q.pending = append(q.pending, part...)
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if err != nil {
			return reply, err
		}
		err = json.Unmarshal(q.pending, &reply)
		q.pending = q.pending[:0]
		if reply.Event == "DEVICE_DELETED" {
			q.deleted[reply.Data.Device] = true
		}
		return reply, err
	}
}

func (q *seedQMP) command(name string, args map[string]string) (json.RawMessage, error) {
	if err := q.conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		return nil, err
	}
	message := struct {
		Execute   string            `json:"execute"`
		Arguments map[string]string `json:"arguments,omitempty"`
	}{name, args}
	if err := json.NewEncoder(q.conn).Encode(message); err != nil {
		return nil, err
	}
	for {
		reply, err := q.read()
		if err != nil {
			return nil, err
		}
		if reply.Error != nil {
			return nil, fmt.Errorf("QMP %s: %s", name, reply.Error.Description)
		}
		if reply.Event == "" {
			return reply.Result, nil
		}
	}
}

func (q *seedQMP) waitDelete(device string, timeout time.Duration) (bool, error) {
	deadline := time.Now().Add(timeout)
	if err := q.conn.SetReadDeadline(deadline); err != nil {
		return false, err
	}
	for !q.deleted[device] && time.Now().Before(deadline) {
		if _, err := q.read(); errors.Is(err, os.ErrDeadlineExceeded) {
			return false, nil
		} else if err != nil {
			return false, err
		}
	}
	return q.deleted[device], nil
}

type seedBlock struct {
	Device   string         `json:"device"`
	Qdev     string         `json:"qdev"`
	Inserted map[string]any `json:"inserted"`
}

func seedAttached(blocks []seedBlock, device, drive, image string) bool {
	for _, block := range blocks {
		if len(block.Inserted) != 0 && (block.Device == drive || block.Inserted["file"] == image ||
			block.Qdev == device || strings.Contains(block.Qdev+"/", "/"+device+"/")) {
			return true
		}
	}
	return false
}

func detachSeed(socket, device, drive, image string, timeout time.Duration) error {
	conn, err := net.DialTimeout("unix", socket, 10*time.Second)
	if err != nil {
		return err
	}
	defer conn.Close()
	q := seedQMP{conn: conn, input: bufio.NewReader(conn), deleted: make(map[string]bool)}
	if err := conn.SetReadDeadline(time.Now().Add(10 * time.Second)); err != nil {
		return err
	}
	greeting, err := q.read()
	if err != nil {
		return err
	}
	if greeting.Greeting == nil {
		return errors.New("no QMP greeting")
	}
	if _, err := q.command("qmp_capabilities", nil); err != nil {
		return err
	}
	if _, err := q.command("device_del", map[string]string{"id": device}); err != nil {
		return err
	}
	released, err := q.waitDelete(device, timeout)
	if err != nil {
		return err
	}
	if !released {
		// WHY: close QEMU's descriptor even when the guest does not release the hotplug device.
		result, err := q.command("human-monitor-command", map[string]string{"command-line": "drive_del " + drive})
		if err != nil {
			return err
		}
		var output string
		if err := json.Unmarshal(result, &output); err != nil {
			return err
		}
		if output != "" {
			return fmt.Errorf("drive_del %s: %s", drive, strings.TrimSpace(output))
		}
	}
	result, err := q.command("query-block", nil)
	if err != nil {
		return err
	}
	var blocks []seedBlock
	if err := json.Unmarshal(result, &blocks); err != nil {
		return err
	}
	if seedAttached(blocks, device, drive, image) {
		return fmt.Errorf("seed drive %s (%s) is still attached", drive, image)
	}
	if !released {
		return fmt.Errorf("the guest did not release seed device %s within %gs", device, timeout.Seconds())
	}
	return nil
}
