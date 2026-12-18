package main

import (
	"bytes"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"hash/crc32"
	"io"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf16"

	"siloai/core/internal/jsonout"
	"siloai/core/internal/primitives"
)

const (
	gptEntries        = 128
	gptEntrySize      = 128
	gptTableSectors   = gptEntries * gptEntrySize / diskSector
	layerTailSectors  = gptTableSectors + 1
	layerBIOSStart    = 2048
	layerBIOSSectors  = 2048
	layerBootStart    = layerBIOSStart + layerBIOSSectors
	layerAlign        = 2048
	layerMaxCount     = 100
	layerVersion      = 2
	layerManifestName = "manifest.json"
)

var (
	layerNamespace     = diskUUID("5f1c0a3e-7d0b-4b8e-9b51-6e2b1f3c2a29")
	biosPartition      = diskUUID("21686148-6449-6e6f-744e-656564454649")
	linuxPartition     = diskUUID("0fc63daf-8483-4772-8e79-3d69d8477de4")
	layerExtentPattern = regexp.MustCompile(`^RW ([0-9]+) FLAT "([^"]+)" 0$`)
	layerDigestPattern = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
)

type diskGUID [16]byte

func diskUUID(value string) diskGUID {
	raw, err := hex.DecodeString(strings.ReplaceAll(value, "-", ""))
	if err != nil || len(raw) != 16 {
		panic("invalid disk GUID")
	}
	return [16]byte(raw)
}

func deterministicDiskGUID(parts ...string) diskGUID {
	hash := sha1.New()
	hash.Write(layerNamespace[:])
	io.WriteString(hash, strings.Join(parts, "/"))
	var id diskGUID
	copy(id[:], hash.Sum(nil))
	id[6] = id[6]&0x0f | 0x50
	id[8] = id[8]&0x3f | 0x80
	return id
}

func (id diskGUID) writeGPT(dest []byte) {
	id[0], id[1], id[2], id[3] = id[3], id[2], id[1], id[0]
	id[4], id[5] = id[5], id[4]
	id[6], id[7] = id[7], id[6]
	copy(dest, id[:])
}

func writePartition(dest []byte, kind, id diskGUID, first, last uint64, name string) {
	kind.writeGPT(dest)
	id.writeGPT(dest[16:])
	binary.LittleEndian.PutUint64(dest[32:], first)
	binary.LittleEndian.PutUint64(dest[40:], last)
	for i, char := range utf16.Encode([]rune(name)) {
		binary.LittleEndian.PutUint16(dest[56+i*2:], char)
	}
}

func gptHeader(current, backup, last, table uint64, uuid diskGUID, checksum uint32) []byte {
	header := make([]byte, diskSector)
	copy(header, "EFI PART")
	binary.LittleEndian.PutUint32(header[8:], 0x00010000)
	binary.LittleEndian.PutUint32(header[12:], 92)
	for i, value := range []uint64{current, backup, 2 + gptTableSectors, last} {
		binary.LittleEndian.PutUint64(header[24+8*i:], value)
	}
	uuid.writeGPT(header[56:])
	binary.LittleEndian.PutUint64(header[72:], table)
	binary.LittleEndian.PutUint32(header[80:], gptEntries)
	binary.LittleEndian.PutUint32(header[84:], gptEntrySize)
	binary.LittleEndian.PutUint32(header[88:], checksum)
	binary.LittleEndian.PutUint32(header[16:], crc32.ChecksumIEEE(header[:92]))
	return header
}

func protectiveMBR(total uint64) []byte {
	mbr := make([]byte, diskSector)
	copy(mbr[0x1be:], []byte{0, 0, 2, 0, 0xee, 0xff, 0xff, 0xff})
	binary.LittleEndian.PutUint32(mbr[0x1c6:], 1)
	binary.LittleEndian.PutUint32(mbr[0x1ca:], uint32(min(total-1, math.MaxUint32)))
	copy(mbr[510:], []byte{0x55, 0xaa})
	return mbr
}

func embedGRUB(mbr, boot, core []byte) ([]byte, []byte, error) {
	if len(boot) != diskSector {
		return nil, nil, fmt.Errorf("boot.img is %d bytes, not %d", len(boot), diskSector)
	}
	sectors := (len(core) + diskSector - 1) / diskSector
	if sectors < 2 || sectors > layerBIOSSectors {
		return nil, nil, fmt.Errorf("core.img needs %d sectors; the BIOS boot partition has %d", sectors, layerBIOSSectors)
	}
	core = append(core, make([]byte, sectors*diskSector-len(core))...)
	// WHY: GRUB boot.img and diskboot.img need the same offsets patched by grub-bios-setup.
	copy(boot[0x03:0x5a], mbr[0x03:0x5a])
	copy(boot[0x1b8:0x1fe], mbr[0x1b8:0x1fe])
	binary.LittleEndian.PutUint64(boot[0x5c:], layerBIOSStart)
	copy(boot[0x66:], []byte{0x90, 0x90})
	copy(boot[510:], []byte{0x55, 0xaa})
	clear(core[diskSector-24 : diskSector-12])
	binary.LittleEndian.PutUint64(core[diskSector-12:], layerBIOSStart+1)
	binary.LittleEndian.PutUint16(core[diskSector-4:], uint16(sectors-1))
	binary.LittleEndian.PutUint16(core[diskSector-2:], 0x820)
	return boot, core, nil
}

type layeredOptions struct {
	out, bootFS, bootImg, coreImg, kernel, initrd, arch, cmdline string
	layers                                                       []string
}

type layerBootFile struct {
	File   string `json:"file"`
	Digest string `json:"sha256"`
}

type layerBoot struct {
	Arch    string        `json:"arch"`
	Cmdline string        `json:"cmdline"`
	Kernel  layerBootFile `json:"kernel"`
	Initrd  layerBootFile `json:"initrd"`
}

type layerRecord struct {
	DiffID  string `json:"diffid"`
	File    string `json:"file"`
	Label   string `json:"label"`
	Sectors uint64 `json:"sectors"`
}

type layerManifest struct {
	Version int           `json:"version"`
	Disk    string        `json:"disk"`
	Sectors uint64        `json:"sectors"`
	Cmdline string        `json:"cmdline"`
	Boot    layerBoot     `json:"boot"`
	Layers  []layerRecord `json:"layers"`
}

func diskSectors(path string) (uint64, error) {
	info, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	if !info.Mode().IsRegular() || info.Size() == 0 || info.Size()%diskSector != 0 {
		return 0, fmt.Errorf("%s is %d bytes, not a non-empty multiple of %d", path, info.Size(), diskSector)
	}
	return uint64(info.Size() / diskSector), nil
}

func copyDiskBytes(source string, dest io.Writer) error {
	file, err := os.Open(source)
	if err != nil {
		return err
	}
	defer file.Close()
	_, err = io.Copy(dest, file)
	return err
}

func publishLayerBootFile(source, dir, name string) (layerBootFile, error) {
	h := sha256.New()
	err := publishDiskFile(filepath.Join(dir, name), 0644, func(file *os.File) error {
		return copyDiskBytes(source, io.MultiWriter(h, file))
	})
	return layerBootFile{File: name, Digest: hex.EncodeToString(h.Sum(nil))}, err
}

func assembleLayeredDisk(opts layeredOptions) (layerManifest, error) {
	var manifest layerManifest
	if opts.arch != "amd64" && opts.arch != "arm64" {
		return manifest, fmt.Errorf("unsupported architecture %q", opts.arch)
	}
	if opts.kernel == "" || opts.initrd == "" || opts.cmdline == "" {
		return manifest, errors.New("a layered disk needs the kernel, the initramfs and the kernel command line")
	}
	if (opts.bootImg == "") != (opts.coreImg == "") {
		return manifest, errors.New("--boot-img and --core-img go together")
	}
	if len(opts.layers) == 0 {
		return manifest, errors.New("a layered disk needs at least one layer")
	}
	if len(opts.layers) > layerMaxCount {
		return manifest, fmt.Errorf("%d image layers; the layered layout supports at most %d (squash the image, or use the ext4 layout)", len(opts.layers), layerMaxCount)
	}
	bootSectors, err := diskSectors(opts.bootFS)
	if err != nil {
		return manifest, err
	}
	headSectors := layerBootStart + (bootSectors+layerAlign-1)/layerAlign*layerAlign
	if headSectors > math.MaxInt64/diskSector {
		return manifest, errors.New("boot extent exceeds maximum file size")
	}
	if err := os.MkdirAll(opts.out, 0755); err != nil {
		return manifest, err
	}
	out, err := primitives.ResolvePath(opts.out, true)
	if err != nil {
		return manifest, err
	}
	var records []layerRecord
	var diffids []string
	total := headSectors + layerTailSectors
	for index, spec := range opts.layers {
		diffid, file, ok := strings.Cut(spec, "=")
		if !ok {
			return manifest, fmt.Errorf("--layer needs DIFFID=PATH, not %q", spec)
		}
		sectors, err := diskSectors(file)
		if err != nil {
			return manifest, err
		}
		resolved, err := primitives.ResolvePath(file, true)
		if err != nil {
			return manifest, err
		}
		relative, err := filepath.Rel(out, resolved)
		if err != nil {
			return manifest, err
		}
		if strings.ContainsAny(relative, "\"\r\n") {
			return manifest, fmt.Errorf("unsupported extent file name %q", relative)
		}
		records = append(records, layerRecord{diffid, relative, fmt.Sprintf("silo-l%03d", index), sectors})
		diffids = append(diffids, diffid)
		total += sectors
	}
	identity := digest([]byte(strings.Join(diffids, "\n")))
	id := deterministicDiskGUID("disk", identity)
	table := make([]byte, gptEntries*gptEntrySize)
	writePartition(table, biosPartition, deterministicDiskGUID("part", identity, "silo-bios"), layerBIOSStart, layerBootStart-1, "silo-bios")
	writePartition(table[gptEntrySize:], linuxPartition, deterministicDiskGUID("part", identity, "silo-boot"), layerBootStart, headSectors-1, "silo-boot")
	start := headSectors
	for i, record := range records {
		writePartition(table[(i+2)*gptEntrySize:], linuxPartition, deterministicDiskGUID("part", identity, record.Label), start, start+record.Sectors-1, record.Label)
		start += record.Sectors
	}
	last := total - layerTailSectors - 1
	crc := crc32.ChecksumIEEE(table)
	primary := gptHeader(1, total-1, last, 2, id, crc)
	backup := gptHeader(total-1, 1, last, total-layerTailSectors, id, crc)
	mbr := protectiveMBR(total)
	var core []byte
	if opts.bootImg != "" {
		boot, err := os.ReadFile(opts.bootImg)
		if err != nil {
			return manifest, err
		}
		core, err = os.ReadFile(opts.coreImg)
		if err != nil {
			return manifest, err
		}
		mbr, core, err = embedGRUB(mbr, boot, core)
		if err != nil {
			return manifest, err
		}
	}
	err = publishDiskFile(filepath.Join(out, "head.img"), 0644, func(file *os.File) error {
		if err := file.Truncate(int64(headSectors * diskSector)); err != nil {
			return err
		}
		if _, err := file.Write(append(append(mbr, primary...), table...)); err != nil {
			return err
		}
		if _, err := file.WriteAt(core, layerBIOSStart*diskSector); err != nil {
			return err
		}
		if _, err := file.Seek(layerBootStart*diskSector, io.SeekStart); err != nil {
			return err
		}
		return copyDiskBytes(opts.bootFS, file)
	})
	if err != nil {
		return manifest, err
	}
	writeFile := func(name string, data []byte) error {
		return publishDiskFile(filepath.Join(out, name), 0644, func(file *os.File) error {
			_, err := file.Write(data)
			return err
		})
	}
	if err := writeFile("tail.img", append(table, backup...)); err != nil {
		return manifest, err
	}
	var desc strings.Builder
	fmt.Fprintf(&desc, "# Disk DescriptorFile\nversion=1\nCID=%s\nparentCID=ffffffff\ncreateType=\"monolithicFlat\"\n\n# Extent description\nRW %d FLAT \"head.img\" 0\n", identity[:8], headSectors)
	for _, record := range records {
		fmt.Fprintf(&desc, "RW %d FLAT \"%s\" 0\n", record.Sectors, record.File)
	}
	fmt.Fprintf(&desc, "RW %d FLAT \"tail.img\" 0\n\n# The Disk Data Base\n#DDB\nddb.virtualHWVersion = \"4\"\nddb.geometry.cylinders = \"%d\"\nddb.geometry.heads = \"16\"\nddb.geometry.sectors = \"63\"\nddb.adapterType = \"ide\"\n", layerTailSectors, min(total/(16*63), 65535))
	if err := writeFile("disk.vmdk", []byte(desc.String())); err != nil {
		return manifest, err
	}
	kernel, err := publishLayerBootFile(opts.kernel, out, "vmlinuz")
	if err != nil {
		return manifest, err
	}
	initrd, err := publishLayerBootFile(opts.initrd, out, "initrd.img")
	if err != nil {
		return manifest, err
	}
	manifest = layerManifest{layerVersion, "disk.vmdk", total, opts.cmdline, layerBoot{opts.arch, opts.cmdline, kernel, initrd}, records}
	content, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return manifest, err
	}
	return manifest, writeFile(layerManifestName, append(content, '\n'))
}

func checkLayeredDisk(out string) (layerManifest, error) {
	var manifest layerManifest
	manifestPath := filepath.Join(out, layerManifestName)
	data, err := os.ReadFile(manifestPath)
	if err != nil {
		return manifest, err
	}
	if err := json.Unmarshal(data, &manifest); err != nil {
		return manifest, err
	}
	if manifest.Version != layerVersion {
		return manifest, fmt.Errorf("%s: layout version %d predates direct kernel boot and the seed disk (version %d); rebuild it: ./bootable.sh --layout layered", manifestPath, manifest.Version, layerVersion)
	}
	if !primitives.NormalizedRelative(manifest.Disk) {
		return manifest, fmt.Errorf("%s: invalid disk path", manifestPath)
	}
	descriptor, err := os.ReadFile(filepath.Join(out, manifest.Disk))
	if err != nil {
		return manifest, err
	}
	var total uint64
	for _, line := range strings.Split(string(descriptor), "\n") {
		if !strings.HasPrefix(line, "RW ") {
			continue
		}
		fields := layerExtentPattern.FindStringSubmatch(line)
		if fields == nil || filepath.IsAbs(fields[2]) {
			return manifest, errors.New("invalid disk extent descriptor")
		}
		count, err := strconv.ParseUint(fields[1], 10, 64)
		if err != nil || count > math.MaxInt64/diskSector || total > math.MaxUint64-count {
			return manifest, errors.New("invalid disk extent size")
		}
		file := filepath.Join(out, fields[2])
		sectors, err := diskSectors(file)
		if err != nil {
			return manifest, err
		}
		if sectors != count {
			return manifest, fmt.Errorf("extent %s does not match the descriptor (%d sectors)", file, count)
		}
		total += count
	}
	if total == 0 || total != manifest.Sectors {
		return manifest, fmt.Errorf("%s: extents cover %d sectors, the manifest says %d", out, total, manifest.Sectors)
	}
	if (manifest.Boot.Arch != "amd64" && manifest.Boot.Arch != "arm64") || manifest.Boot.Cmdline == "" {
		return manifest, fmt.Errorf("%s: no boot architecture or kernel command line", manifestPath)
	}
	for i, record := range []layerBootFile{manifest.Boot.Kernel, manifest.Boot.Initrd} {
		name := []string{"vmlinuz", "initrd.img"}[i]
		if record.File != name {
			return manifest, fmt.Errorf("%s: unexpected boot file %q", manifestPath, record.File)
		}
		checksum := sha256.New()
		file := filepath.Join(out, name)
		if err := copyDiskBytes(file, checksum); err != nil {
			return manifest, err
		}
		if hex.EncodeToString(checksum.Sum(nil)) != record.Digest {
			return manifest, fmt.Errorf("%s: SHA256 does not match the manifest; rebuild: ./bootable.sh --layout layered", file)
		}
	}
	return manifest, nil
}

func digestArchiveName(value string) (string, error) {
	if !layerDigestPattern.MatchString(value) {
		return "", fmt.Errorf("unexpected digest %q", value)
	}
	return value[len("sha256:"):], nil
}

func layeredArchiveLayers(dir string) ([]map[string]any, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	data, err := root.ReadFile(layerManifestName)
	if err != nil {
		return nil, err
	}
	var configPath string
	var paths, diffids []string
	if bytes.HasPrefix(bytes.TrimSpace(data), []byte("{")) {
		var manifest struct {
			Config struct {
				Digest string `json:"digest"`
			} `json:"config"`
			Layers []struct {
				Digest    string `json:"digest"`
				MediaType string `json:"mediaType"`
			} `json:"layers"`
		}
		if err := json.Unmarshal(data, &manifest); err != nil {
			return nil, err
		}
		configPath, err = digestArchiveName(manifest.Config.Digest)
		if err != nil {
			return nil, err
		}
		for _, layer := range manifest.Layers {
			if !strings.HasSuffix(layer.MediaType, ".tar") {
				return nil, fmt.Errorf("layer %s is compressed (%s); save with --uncompressed", layer.Digest, layer.MediaType)
			}
			name, err := digestArchiveName(layer.Digest)
			if err != nil {
				return nil, err
			}
			paths = append(paths, name)
			diffids = append(diffids, layer.Digest)
		}
	} else {
		var images []struct {
			Config string
			Layers []string
		}
		if err := json.Unmarshal(data, &images); err != nil {
			return nil, err
		}
		if len(images) != 1 {
			return nil, errors.New("the image archive must hold exactly one image")
		}
		configPath, paths = images[0].Config, images[0].Layers
	}
	data, err = root.ReadFile(configPath)
	if err != nil {
		return nil, err
	}
	var configuration struct {
		RootFS struct {
			DiffIDs []string `json:"diff_ids"`
		} `json:"rootfs"`
	}
	if err := json.Unmarshal(data, &configuration); err != nil {
		return nil, err
	}
	if len(diffids) > 0 && !slices.Equal(diffids, configuration.RootFS.DiffIDs) {
		return nil, errors.New("the saved layers are not the image's uncompressed diffIDs")
	}
	diffids = configuration.RootFS.DiffIDs
	if len(diffids) != len(paths) {
		return nil, errors.New("the image archive lists a different number of layers and diffIDs")
	}
	layers := make([]map[string]any, 0, len(paths))
	for i, path := range paths {
		if _, err := digestArchiveName(diffids[i]); err != nil {
			return nil, err
		}
		if filepath.IsAbs(path) || slices.Contains(strings.Split(path, "/"), "..") {
			return nil, fmt.Errorf("layer path %q leaves the archive", path)
		}
		layers = append(layers, map[string]any{"path": path, "diffid": diffids[i]})
	}
	return layers, nil
}

func runLayeredDisk(args []string) error {
	if err := layeredDiskCommand(args, os.Stdout); err != nil {
		return fmt.Errorf("layered_disk: %w", err)
	}
	return nil
}

func layeredDiskCommand(args []string, output io.Writer) error {
	if len(args) < 2 {
		return errors.New("usage: layered_disk layers|assemble|check|boot")
	}
	switch args[0] {
	case "layers":
		if len(args) != 2 {
			return errors.New("layers requires one image directory")
		}
		layers, err := layeredArchiveLayers(args[1])
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(output, jsonout.PythonASCII(layers))
		return err
	case "check":
		if len(args) != 2 {
			return errors.New("check requires one image directory")
		}
		_, err := checkLayeredDisk(args[1])
		return err
	case "boot":
		var arch string
		dir := args[1]
		options := args[2:]
		if len(args) == 4 && args[1] == "--arch" {
			dir, options = args[3], args[1:3]
		} else if len(args) == 3 && strings.HasPrefix(args[1], "--arch=") {
			dir, options = args[2], args[1:2]
		}
		if err := parseOptions("layered_disk boot", options, map[string]*string{"arch": &arch}, nil, "arch"); err != nil {
			return err
		}
		out, err := primitives.ResolvePath(dir, false)
		if err != nil {
			return err
		}
		record, err := checkLayeredDisk(out)
		if err != nil {
			return err
		}
		if record.Boot.Arch != arch {
			return fmt.Errorf("%s is a %s image, not %s", out, record.Boot.Arch, arch)
		}
		if strings.ContainsAny(record.Boot.Cmdline, "\t\n") {
			return fmt.Errorf("%s: the kernel command line has a tab or newline", filepath.Join(out, layerManifestName))
		}
		_, err = fmt.Fprintf(output, "%s\t%s\t%s\n", filepath.Join(out, record.Boot.Kernel.File), filepath.Join(out, record.Boot.Initrd.File), record.Boot.Cmdline)
		return err
	case "assemble":
		var opts layeredOptions
		parser := flag.NewFlagSet("layered_disk assemble", flag.ContinueOnError)
		parser.StringVar(&opts.arch, "arch", "amd64", "")
		for name, ptr := range map[string]*string{
			"out": &opts.out, "boot-fs": &opts.bootFS, "boot-img": &opts.bootImg, "core-img": &opts.coreImg,
			"kernel": &opts.kernel, "initrd": &opts.initrd, "cmdline": &opts.cmdline,
		} {
			parser.StringVar(ptr, name, "", "")
		}
		parser.Func("layer", "", func(value string) error {
			opts.layers = append(opts.layers, value)
			return nil
		})
		if err := parser.Parse(args[1:]); err != nil {
			return err
		}
		if opts.out == "" || opts.bootFS == "" || parser.NArg() != 0 {
			return errors.New("assemble requires --out and --boot-fs")
		}
		manifest, err := assembleLayeredDisk(opts)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintf(output, "%d layers, %d MiB virtual\n", len(manifest.Layers), manifest.Sectors*diskSector/(1<<20))
		return err
	default:
		return fmt.Errorf("unknown operation %q", args[0])
	}
}
