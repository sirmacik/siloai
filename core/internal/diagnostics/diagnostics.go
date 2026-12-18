package diagnostics

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"

	"siloai/core/internal/primitives"
)

const (
	MaxScan    = 4 * 1024 * 1024
	MaxFile    = 256 * 1024
	MaxFiles   = 256
	MaxEntries = 2048
	MaxDepth   = 16
)

var (
	Capabilities = []string{
		"explicit-env",
		"no-ambient-auth",
		"scoped-state",
		"runtime-hardening",
		"enforced-egress",
		"service-transport",
	}
	Stages       = []string{"launcher", "broker", "model", "output", "scanner"}
	Statuses     = []string{"allowed", "denied", "failed", "observed"}
	NumericFields = []string{"duration_ms", "request_bytes", "response_bytes", "http_status", "finding_count"}
	Remediations = map[string]string{
		"capability_denied":        "Review required capabilities in the host-owned policy and select an adapter that enforces them.",
		"unsafe_input":             "Correct the selected input in trusted configuration; do not weaken boundary checks.",
		"upstream_error":           "Check provider availability and host-side credential configuration without capturing response bodies.",
		"budget_exhausted":         "Review the configured session budget before starting another request.",
		"runtime_failed":           "Check runtime availability and the protection status report; do not persist raw guest console output.",
		"scan_detected":            "Review the selected content privately and remove sensitive material before transmission or export.",
		"scan_incomplete":          "Reduce the selected input or increase an explicit scan budget; unscanned bytes are not cleared.",
		"policy_report":            "Configured protections require runtime evidence before they can be reported as observed.",
		"diagnostic_input_invalid": "Supply valid host-owned diagnostic input; raw input details were omitted.",
	}
	Patterns = map[string]*regexp.Regexp{
		"private_key_header":    regexp.MustCompile(`-----BEGIN (?:RSA |EC |OPENSSH |DSA |ENCRYPTED )?PRIVATE KEY-----`),
		"credential_assignment": regexp.MustCompile(`(?i)\b(?:api[_-]?key|access[_-]?token|secret[_-]?key|password)\b["']?\s*[:=]\s*["']?[^\s"',;]{8,256}`),
		"bearer_header":         regexp.MustCompile(`(?i)\bauthorization\s*:\s*bearer\s+[A-Za-z0-9._~+/-]{16,512}`),
	}
	hex64Pattern = regexp.MustCompile(`^[0-9a-f]{64}$`)
	ErrInvalid   = errors.New("invalid diagnostic input")
)

func identifier(v any) any {
	if s, ok := v.(string); ok && hex64Pattern.MatchString(s) {
		return s
	}
	return nil
}

func toNonNegInt(v any) (int64, bool) {
	switch n := v.(type) {
	case int:
		if n >= 0 {
			return int64(n), true
		}
	case int64:
		if n >= 0 {
			return n, true
		}
	case float64:
		if n >= 0 && n <= float64(int64(1)<<53-1) && n == float64(int64(n)) {
			return int64(n), true
		}
	}
	return 0, false
}

func ProtectionReport(policy map[string]any, observations map[string]string) (map[string]any, error) {
	if policy == nil {
		return nil, ErrInvalid
	}
	rawCaps, ok1 := policy["capabilities"].([]any)
	rawReq, ok2 := policy["required"].([]any)
	if !ok1 || !ok2 {
		return nil, ErrInvalid
	}
	declared := map[string]bool{}
	for _, c := range rawCaps {
		if s, ok := c.(string); ok && slices.Contains(Capabilities, s) {
			declared[s] = true
		}
	}
	needed := map[string]bool{}
	knownReq := 0
	for _, r := range rawReq {
		if s, ok := r.(string); ok && slices.Contains(Capabilities, s) {
			needed[s] = true
			knownReq++
		}
	}
	controls := map[string]any{}
	for _, name := range Capabilities {
		obs := ""
		if observations != nil {
			obs = observations[name]
		}
		if obs != "observed" && obs != "failed" && obs != "unavailable" {
			obs = "unverified"
		}
		controls[name] = map[string]any{
			"configured":       declared[name],
			"required":         needed[name],
			"runtime_evidence": obs,
		}
	}
	profile := "unknown"
	if p, ok := policy["profile"].(string); ok && (p == "legacy" || p == "scoped") {
		profile = p
	}
	rt := "unknown"
	if r, ok := policy["runtime"].(string); ok && slices.Contains([]string{"podman", "docker", "vm", "container"}, r) {
		rt = r
	}
	isolated, _ := policy["isolated"].(bool)
	ghGranted, _ := policy["gh"].(bool)
	envCount := 0
	if envList, ok := policy["env_names"].([]any); ok {
		envCount = len(envList)
	}
	return map[string]any{
		"schema":                 "siloai.diagnostics.v1",
		"kind":                   "protection_report",
		"profile":                profile,
		"runtime":                rt,
		"scope":                  identifier(policy["scope"]),
		"policy_fingerprint":     identifier(policy["fingerprint"]),
		"isolated":               isolated,
		"explicit_env_grants":    envCount,
		"gh_granted":             ghGranted,
		"controls":               controls,
		"unknown_required_count": len(rawReq) - knownReq,
		"remediation":            Remediations["policy_report"],
	}, nil
}

func MetadataEvent(stage, code, status string, policy map[string]any, capability string, metrics map[string]any) (map[string]any, error) {
	rem, remOK := Remediations[code]
	if !slices.Contains(Stages, stage) || !remOK || !slices.Contains(Statuses, status) {
		return nil, ErrInvalid
	}
	out := map[string]any{
		"schema":      "siloai.diagnostics.v1",
		"kind":        "event",
		"stage":       stage,
		"code":        code,
		"status":      status,
		"remediation": rem,
	}
	if policy != nil {
		out["scope"] = identifier(policy["scope"])
		out["policy_fingerprint"] = identifier(policy["fingerprint"])
	}
	if capability != "" && slices.Contains(Capabilities, capability) {
		out["capability"] = capability
	}
	cleanMetrics := map[string]any{}
	for k, v := range metrics {
		if slices.Contains(NumericFields, k) {
			if n, ok := toNonNegInt(v); ok {
				cleanMetrics[k] = n
			}
		}
	}
	out["metrics"] = cleanMetrics
	return out, nil
}

func ScanBytes(content []byte, maxBytes int) (map[string]any, error) {
	if maxBytes <= 0 || maxBytes > MaxScan {
		return nil, ErrInvalid
	}
	truncated := len(content) > maxBytes
	selected := content
	if truncated {
		selected = content[:maxBytes]
	}
	counts := map[string]int{}
	detected := false
	for name, pat := range Patterns {
		matches := pat.FindAllIndex(selected, -1)
		counts[name] = len(matches)
		if len(matches) > 0 {
			detected = true
		}
	}
	coverage := "selected_bytes_only"
	if truncated {
		coverage = "incomplete"
	}
	return map[string]any{
		"schema":        "siloai.diagnostics.v1",
		"kind":          "secret_scan",
		"bytes_scanned": len(selected),
		"truncated":     truncated,
		"findings":      counts,
		"detected":      detected,
		"coverage":      coverage,
	}, nil
}

func ScanTree(rootPath string, maxBytes, maxFileBytes, maxFiles int) (map[string]any, error) {
	if maxBytes <= 0 || maxFileBytes <= 0 || maxFiles <= 0 || maxBytes > MaxScan || maxFileBytes > MaxFile || maxFiles > MaxFiles {
		return nil, ErrInvalid
	}
	root, err := primitives.Directory(rootPath, false, false)
	if err != nil {
		return nil, err
	}
	defer root.Close()

	bytesScanned := 0
	filesScanned := 0
	entriesSeen := 0
	skippedEntries := 0
	truncated := false
	findings := map[string]int{}
	for name := range Patterns {
		findings[name] = 0
	}

	var visit func(dir *os.Root, depth int)
	visit = func(dir *os.Root, depth int) {
		if depth > MaxDepth {
			truncated = true
			return
		}
		f, err := dir.Open(".")
		if err != nil {
			skippedEntries++
			return
		}
		entries, err := f.ReadDir(-1)
		_ = f.Close()
		if err != nil {
			skippedEntries++
			return
		}
		for _, entry := range entries {
			if entriesSeen >= MaxEntries || filesScanned >= maxFiles || bytesScanned >= maxBytes {
				truncated = true
				break
			}
			entriesSeen++
			name := entry.Name()
			info, err := dir.Lstat(name)
			if err != nil {
				skippedEntries++
				continue
			}
			if info.Mode()&os.ModeSymlink != 0 {
				skippedEntries++
				continue
			}
			if info.IsDir() {
				sub, err := dir.OpenRoot(name)
				if err != nil {
					skippedEntries++
					continue
				}
				visit(sub, depth+1)
				_ = sub.Close()
				continue
			}
			if info.Mode().IsRegular() {
				file, opened, err := primitives.OpenRegular(dir, name, os.O_RDONLY)
				if err != nil {
					skippedEntries++
					continue
				}
				_ = opened
				budget := maxFileBytes
				if rem := maxBytes - bytesScanned; rem < budget {
					budget = rem
				}
				buf := make([]byte, budget+1)
				n, readErr := io.ReadFull(file, buf)
				_ = file.Close()
				if readErr != nil && !errors.Is(readErr, io.EOF) && !errors.Is(readErr, io.ErrUnexpectedEOF) {
					skippedEntries++
					continue
				}
				res, err := ScanBytes(buf[:n], budget)
				if err != nil {
					skippedEntries++
					continue
				}
				bytesScanned += res["bytes_scanned"].(int)
				filesScanned++
				if res["truncated"].(bool) {
					truncated = true
				}
				for k, v := range res["findings"].(map[string]int) {
					findings[k] += v
				}
				continue
			}
			skippedEntries++
		}
	}

	visit(root, 0)
	detected := false
	for _, count := range findings {
		if count > 0 {
			detected = true
			break
		}
	}
	coverage := "selected_files_only"
	if truncated || skippedEntries > 0 {
		coverage = "incomplete"
	}
	return map[string]any{
		"schema":          "siloai.diagnostics.v1",
		"kind":            "secret_scan",
		"bytes_scanned":   bytesScanned,
		"files_scanned":   filesScanned,
		"entries_seen":    entriesSeen,
		"skipped_entries": skippedEntries,
		"truncated":       truncated,
		"findings":        findings,
		"detected":        detected,
		"coverage":        coverage,
	}, nil
}

func InvalidInputJSON() string {
	ev, _ := MetadataEvent("launcher", "diagnostic_input_invalid", "failed", nil, "", nil)
	raw, _ := json.Marshal(ev)
	return string(raw)
}

func SHA256Hex(b []byte) string {
	sum := sha256.Sum256(b)
	return fmt.Sprintf("%x", sum)
}
