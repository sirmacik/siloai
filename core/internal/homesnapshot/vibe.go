package homesnapshot

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/BurntSushi/toml"

	"siloai/core/internal/primitives"
)

var (
	vibeActive = []struct{ key, table string }{
		{"active_model", "models"}, {"active_transcribe_model", "transcribe_models"}, {"active_tts_model", "tts_models"},
	}
	// WHY: each model table names its provider table; a model whose provider the filter dropped goes with it.
	vibeTables = []struct{ table, providers string }{
		{"providers", ""}, {"models", "providers"}, {"transcribe_providers", ""},
		{"transcribe_models", "transcribe_providers"}, {"tts_providers", ""}, {"tts_models", "tts_providers"},
	}
	vibeSecretField = regexp.MustCompile(`(?i)(^|[_-])(secret|password|credentials?|authorization|headers?|token)($|[_-])|(^|[_-])key$|apikey`)
	vibeBareKey     = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	vibeScheme      = regexp.MustCompile(`^[a-z][a-z0-9+.-]*://`)
)

func vibeString(value string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range value {
		switch {
		case r == '"' || r == '\\':
			b.WriteByte('\\')
			b.WriteRune(r)
		case r == '\n':
			b.WriteString(`\n`)
		case r == '\r':
			b.WriteString(`\r`)
		case r == '\t':
			b.WriteString(`\t`)
		case r < 0x20 || r == 0x7f:
			fmt.Fprintf(&b, `\u%04x`, r)
		default:
			b.WriteRune(r)
		}
	}
	b.WriteByte('"')
	return b.String()
}

// vibeValue renders a scalar like lib/primitives.py toml_value; ok is false for a value the seed drops.
func vibeValue(value any) (string, bool) {
	switch v := value.(type) {
	case string:
		return vibeString(v), true
	case bool:
		return strconv.FormatBool(v), true
	case int64:
		return strconv.FormatInt(v, 10), true
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return "", false
		}
		text := strconv.FormatFloat(v, 'g', -1, 64)
		if !strings.ContainsAny(text, ".eEn") {
			text += ".0"
		}
		return text, true
	}
	return "", false
}

func vibeLocal(entry map[string]any) bool {
	base, ok := entry["api_base"].(string)
	if !ok {
		return false
	}
	host := strings.ToLower(strings.TrimSpace(base))
	host = vibeScheme.ReplaceAllString(host, "")
	host, _, _ = strings.Cut(host, "/")
	if i := strings.LastIndex(host, "@"); i >= 0 {
		host = host[i+1:]
	}
	if end := strings.Index(host, "]"); strings.HasPrefix(host, "[") && end >= 0 {
		host = host[:end+1]
	} else {
		host, _, _ = strings.Cut(host, ":")
	}
	return slices.Contains([]string{"localhost", "127.0.0.1", "::1", "0.0.0.0", "[::1]"}, host) || strings.HasPrefix(host, "127.")
}

// VibeSeed renders the project's .vibe/config.toml from a parsed host vibe config (nil when it has nothing to seed).
// It keeps the active-model names and the provider/model tables, with scalar fields of non-secret names only;
// it mirrors vibe_seed in lib/home_snapshot.py byte for byte.
func VibeSeed(document map[string]any) []byte {
	type key struct{ table, name string }
	tables := map[string][]map[string]any{}
	dropped := map[key]bool{}
	for _, t := range vibeTables {
		for _, entry := range vibeEntries(document[t.table]) {
			name, ok := entry["name"].(string)
			if !ok {
				continue
			}
			if t.providers == "" && vibeLocal(entry) {
				dropped[key{t.table, name}] = true
				continue
			}
			if provider, _ := entry["provider"].(string); t.providers != "" && dropped[key{t.providers, provider}] {
				dropped[key{t.table, name}] = true
				if alias, ok := entry["alias"].(string); ok {
					dropped[key{t.table, alias}] = true
				}
				continue
			}
			fields := map[string]any{}
			for k, v := range entry {
				if _, ok := vibeValue(v); ok && vibeBareKey.MatchString(k) && !vibeSecretField.MatchString(k) {
					fields[k] = v
				}
			}
			tables[t.table] = append(tables[t.table], fields)
		}
	}
	var lines []string
	for _, a := range vibeActive {
		if value, ok := document[a.key].(string); ok && !dropped[key{a.table, value}] {
			lines = append(lines, a.key+" = "+vibeString(value))
		}
	}
	for _, t := range vibeTables {
		for _, fields := range tables[t.table] {
			lines = append(lines, "", "[["+t.table+"]]")
			var order []string
			for _, first := range []string{"name", "provider", "alias"} {
				if _, ok := fields[first]; ok {
					order = append(order, first)
				}
			}
			var rest []string
			for k := range fields {
				if k != "name" && k != "provider" && k != "alias" {
					rest = append(rest, k)
				}
			}
			slices.Sort(rest)
			for _, k := range append(order, rest...) {
				text, _ := vibeValue(fields[k])
				lines = append(lines, k+" = "+text)
			}
		}
	}
	if len(lines) == 0 {
		return nil
	}
	return []byte(VibeHeader + strings.Join(lines, "\n") + "\n")
}

// HostVibeSeed reads ~/.vibe/config.toml of the host; a missing file gives (nil, ""), anything else that
// yields no seed gives a report note.
func HostVibeSeed(hostHome string) ([]byte, string) {
	path := filepath.Join(hostHome, ".vibe", "config.toml")
	if _, err := os.Lstat(path); err != nil {
		return nil, ""
	}
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		return nil, fmt.Sprintf("cannot read the host vibe config: %v", err)
	}
	if info, err := os.Stat(resolved); err != nil || !info.Mode().IsRegular() {
		return nil, "the host vibe config is not a regular file"
	}
	content, _, err := primitives.ReadFile(resolved, primitives.MaxFile)
	if err != nil {
		return nil, fmt.Sprintf("cannot read the host vibe config: %v", err)
	}
	var document map[string]any
	if _, err := toml.Decode(string(content), &document); err != nil {
		return nil, fmt.Sprintf("cannot read the host vibe config: %v", err)
	}
	seed := VibeSeed(document)
	if seed == nil {
		return nil, "the host vibe config has no providers, models or active model"
	}
	return seed, ""
}

// vibeEntries lists the tables of an array value: [[x]] arrays decode to []map[string]any, inline arrays to []any.
func vibeEntries(value any) []map[string]any {
	switch v := value.(type) {
	case []map[string]any:
		return v
	case []any:
		var out []map[string]any
		for _, item := range v {
			if table, ok := item.(map[string]any); ok {
				out = append(out, table)
			}
		}
		return out
	}
	return nil
}
