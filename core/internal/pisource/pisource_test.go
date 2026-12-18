package pisource

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFixtureRows(t *testing.T) {
	fixture := filepath.Join("..", "..", "..", "test", "fixtures", "pi-git-sources.tsv")
	data, err := os.ReadFile(fixture)
	if err != nil {
		t.Fatalf("read fixture: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(string(data)), "\n")
	if len(lines) < 200 {
		t.Fatalf("unexpectedly few fixture lines: %d", len(lines))
	}
	for idx, line := range lines {
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Split(line, "\t")
		if len(fields) < 2 {
			t.Fatalf("line %d: invalid row %q", idx+1, line)
		}
		source := fields[0]
		ident, dir, ref, ok := Parse(source)
		if fields[1] == "None" {
			if ok {
				t.Errorf("line %d (%s): got (%q, %q, %q), want None", idx+1, source, ident, dir, ref)
			}
			continue
		}
		if len(fields) < 3 || len(fields) > 4 {
			t.Fatalf("line %d: invalid expected columns %q", idx+1, line)
		}
		wantRef := ""
		if len(fields) == 4 {
			wantRef = fields[3]
		}
		if !ok || ident != fields[1] || dir != fields[2] || ref != wantRef {
			t.Errorf("line %d (%s): got (%q, %q, %q, ok=%t), want (%q, %q, %q)",
				idx+1, source, ident, dir, ref, ok, fields[1], fields[2], wantRef)
		}
	}
}

func FuzzParse(f *testing.F) {
	for _, seed := range []string{
		"git:github.com/u/r@main",
		"https://[::1]/a/b@v1?x[0]=1",
		"git:git@Example.org:A/B",
		"npm:x",
		"./local",
	} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, s string) {
		ident, dir, ref, ok := Parse(s)
		if !ok {
			return
		}
		if !strings.HasPrefix(ident, "git:") || dir == "" || strings.HasPrefix(ref, "-") {
			t.Fatalf("invalid accepted output for %q: (%q, %q, %q)", s, ident, dir, ref)
		}
	})
}

func TestNumericHostsAndLargePorts(t *testing.T) {
	zeros := strings.Repeat("0", 5000)
	for _, tc := range []struct {
		source, key, ref string
	}{
		{"https://" + strings.Repeat("1", 5000) + "/a/b", "", ""},
		{"https://1." + zeros + "1/a/b", "git:1.0.0.1/a/b", ""},
		{"https://example.org:" + zeros + "80/a/b", "git:example.org/a/b", ""},
		{"https://example.org:" + strings.Repeat("9", 5000) + "/a/b", "", ""},
		{"https://github.com/u/r#v1%20", "git:github.com/u/r", "v1 "},
		{"https://example.org/a[1]/b", "", ""},
	} {
		key, _, ref, ok := Parse(tc.source)
		if ok != (tc.key != "") || key != tc.key || ref != tc.ref {
			t.Errorf("source length %d: (%q, %q, %t), want (%q, %q)", len(tc.source), key, ref, ok, tc.key, tc.ref)
		}
	}
}
