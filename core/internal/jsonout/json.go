package jsonout

import (
	"encoding/json"
	"fmt"
	"io"
	"slices"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

// WHY: old scoped homes and fingerprints depend on Python's ASCII JSON escaping and separator spacing.
func PythonASCII(value any) string {
	switch v := value.(type) {
	case map[string]any:
		keys := make([]string, 0, len(v))
		for key := range v {
			keys = append(keys, key)
		}
		slices.Sort(keys)
		fields := make([]string, 0, len(keys))
		for _, key := range keys {
			fields = append(fields, PythonASCII(key)+": "+PythonASCII(v[key]))
		}
		return "{" + strings.Join(fields, ", ") + "}"
	case []string:
		items := make([]string, 0, len(v))
		for _, item := range v {
			items = append(items, PythonASCII(item))
		}
		return "[" + strings.Join(items, ", ") + "]"
	case []any:
		items := make([]string, 0, len(v))
		for _, item := range v {
			items = append(items, PythonASCII(item))
		}
		return "[" + strings.Join(items, ", ") + "]"
	case []map[string]any:
		items := make([]string, 0, len(v))
		for _, item := range v {
			items = append(items, PythonASCII(item))
		}
		return "[" + strings.Join(items, ", ") + "]"
	case string:
		var result strings.Builder
		result.WriteByte('"')
		for len(v) > 0 {
			r, size := decodePathRune(v)
			v = v[size:]
			switch {
			case r >= 0x10000:
				first, second := utf16.EncodeRune(r)
				fmt.Fprintf(&result, "\\u%04x\\u%04x", first, second)
			case r >= 0x7f:
				fmt.Fprintf(&result, "\\u%04x", r)
			case r < 0x20 || r == '"' || r == '\\':
				encoded, _ := json.Marshal(string(r))
				result.Write(encoded[1 : len(encoded)-1])
			default:
				result.WriteRune(r)
			}
		}
		result.WriteByte('"')
		return result.String()
	default:
		encoded, _ := json.Marshal(value)
		return string(encoded)
	}
}

func decodePathRune(value string) (rune, int) {
	r, size := utf8.DecodeRuneInString(value)
	if r == utf8.RuneError && size == 1 {
		return 0xdc00 + rune(value[0]), 1
	}
	return r, size
}

func Encode(w io.Writer, value any) error {
	encoder := json.NewEncoder(w)
	encoder.SetEscapeHTML(false)
	return encoder.Encode(value)
}
