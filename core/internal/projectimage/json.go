package projectimage

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"siloai/core/internal/jsonout"
)

type jsonField struct {
	key   string
	value any
}

// WHY: the seed digest and build-info hashes include Python's insertion order and JSON encoding.
type jsonObject struct {
	keys   []string
	values map[string]any
}

func object(fields ...jsonField) *jsonObject {
	out := &jsonObject{values: make(map[string]any, len(fields))}
	for _, field := range fields {
		out.set(field.key, field.value)
	}
	return out
}

func (o *jsonObject) set(key string, value any) {
	if _, exists := o.values[key]; !exists {
		o.keys = append(o.keys, key)
	}
	o.values[key] = value
}

func (o *jsonObject) clone() *jsonObject {
	return &jsonObject{keys: slices.Clone(o.keys), values: maps.Clone(o.values)}
}

func decodeJSON(data []byte) (any, error) {
	if !utf8.Valid(data) {
		return nil, errors.New("invalid UTF-8")
	}
	parser := json.NewDecoder(bytes.NewReader(data))
	parser.UseNumber()
	document, err := readJSONValue(parser, 0)
	if err != nil {
		return nil, err
	}
	if _, err := parser.Token(); err != io.EOF {
		return nil, errors.New("trailing data after JSON")
	}
	return document, nil
}

func readJSONValue(parser *json.Decoder, depth int) (any, error) {
	if depth > 1000 {
		return nil, errors.New("JSON nesting exceeds 1000 levels")
	}
	token, err := parser.Token()
	if err != nil {
		return nil, err
	}
	switch token {
	case json.Delim('{'):
		result := object()
		for parser.More() {
			key, err := parser.Token()
			if err != nil {
				return nil, err
			}
			value, err := readJSONValue(parser, depth+1)
			if err != nil {
				return nil, err
			}
			result.set(key.(string), value)
		}
		_, err = parser.Token()
		return result, err
	case json.Delim('['):
		result := []any{}
		for parser.More() {
			value, err := readJSONValue(parser, depth+1)
			if err != nil {
				return nil, err
			}
			result = append(result, value)
		}
		_, err = parser.Token()
		return result, err
	default:
		if _, delimiter := token.(json.Delim); delimiter {
			return nil, errors.New("unexpected JSON delimiter")
		}
		return token, nil
	}
}

func compactJSON(value any) []byte {
	var out strings.Builder
	writeJSON(&out, value)
	return []byte(out.String())
}

func writeJSON(out *strings.Builder, value any) {
	switch content := value.(type) {
	case *jsonObject:
		if content == nil {
			out.WriteString("null")
			return
		}
		out.WriteByte('{')
		for i, key := range content.keys {
			if i != 0 {
				out.WriteString(", ")
			}
			out.WriteString(jsonout.PythonASCII(key))
			out.WriteString(": ")
			writeJSON(out, content.values[key])
		}
		out.WriteByte('}')
	case []any:
		out.WriteByte('[')
		for i, item := range content {
			if i != 0 {
				out.WriteString(", ")
			}
			writeJSON(out, item)
		}
		out.WriteByte(']')
	case json.Number:
		out.WriteString(pythonNumber(content))
	default:
		out.WriteString(jsonout.PythonASCII(value))
	}
}

func pythonNumber(number json.Number) string {
	value := number.String()
	if !strings.ContainsAny(value, ".eE") {
		if value == "-0" {
			return "0"
		}
		return value
	}
	f, err := number.Float64()
	if err != nil {
		return value
	}
	if f != 0 && (f <= -1e16 || f >= 1e16 || (f > -1e-4 && f < 1e-4)) {
		return strconv.FormatFloat(f, 'e', -1, 64)
	}
	fixed := strconv.FormatFloat(f, 'f', -1, 64)
	if !strings.Contains(fixed, ".") {
		return fixed + ".0"
	}
	return fixed
}

func prettyJSON(value any) []byte {
	encoded := compactJSON(value)
	var pretty bytes.Buffer
	if err := json.Indent(&pretty, encoded, "", "  "); err != nil {
		return append(encoded, '\n')
	}
	pretty.WriteByte('\n')
	return pretty.Bytes()
}
