package config

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"unicode/utf8"

	"github.com/BurntSushi/toml"
	"siloai/core/internal/primitives"
)

func ReadTOML(path string) (map[string]any, error) {
	data, _, err := primitives.ReadFile(path, primitives.MaxFile)
	if errors.Is(err, os.ErrNotExist) {
		data = nil
	} else if err != nil {
		return nil, err
	}
	document, err := DecodeTOML(data)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return document, nil
}

func DecodeTOML(data []byte) (map[string]any, error) {
	if len(data) > primitives.MaxFile || !utf8.Valid(data) || strings.HasPrefix(string(data), "\ufeff") {
		return nil, errors.New("invalid or oversized UTF-8 TOML")
	}
	// WARN: this upstream switch widens the grammar beyond Python 3.11–3.14's tomllib.
	if _, enabled := os.LookupEnv("BURNTSUSHI_TOML_110"); enabled {
		return nil, errors.New("unset BURNTSUSHI_TOML_110 to read TOML 1.0 config")
	}
	document := make(map[string]any)
	if _, err := toml.Decode(string(data), &document); err != nil {
		return nil, err
	}
	return document, nil
}
