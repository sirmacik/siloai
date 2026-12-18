package projectimage

import (
	"archive/tar"
	"bytes"
	"context"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

const tokenChars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"

type secretPattern struct {
	name    string
	pattern *regexp.Regexp
	before  string
	after   string
	exclude *regexp.Regexp
}

var (
	alnumUnderscore = strings.TrimSuffix(tokenChars, "-")
	credentialNames = append(slices.Clone(trusted.LoginFileNames),
		"mcp-auth.json", "api-key", "oauth_creds.json", "google_accounts.json", "hosts.yml", ".env",
		".netrc", ".npmrc", "id_rsa", "id_ed25519", "antigravity-oauth-token", "plugin-secrets.json",
		"credential-user-scope",
	)
	secretPatterns = []secretPattern{
		// WHY: an embedded bare token prefix can join adjacent Go string data and match the pack's secret scanner.
		{"anthropic-key", regexp.MustCompile("sk[-]ant-[A-Za-z0-9_-]{20,}"), tokenChars, "", nil},
		{"openai-key", regexp.MustCompile("sk-[A-Za-z0-9_-]{40,}"), tokenChars, "", regexp.MustCompile("^sk[-]ant-")},
		{"github-token", regexp.MustCompile("gh[pousr]_[A-Za-z0-9]{36}"), alnumUnderscore, alnumUnderscore, nil},
		{"github-pat", regexp.MustCompile("github_pat_[A-Za-z0-9]{22}_[A-Za-z0-9]{59}"), alnumUnderscore, alnumUnderscore, nil},
		{"slack-token", regexp.MustCompile("xox[abprs]-[A-Za-z0-9-]{20,}"), tokenChars, "", nil},
		{"aws-access-key", regexp.MustCompile("AKIA[0-9A-Z]{16}"), strings.TrimSuffix(alnumUnderscore, "_") + "/+", strings.TrimSuffix(alnumUnderscore, "_") + "/+", regexp.MustCompile("^AKIAIOSFODNN7EXAMPLE$")},
		{"google-api-key", regexp.MustCompile("AIza[0-9A-Za-z_-]{35}"), tokenChars, tokenChars, nil},
		{"private-key", regexp.MustCompile("-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----\r?\n[A-Za-z0-9+/=]{40,}"), "", "", nil},
	}
	secretKeys    = []string{"apikey", "api_key", "token", "authorization", "secret", "password"}
	envKey        = regexp.MustCompile("^[A-Z_][A-Z0-9_]*$")
	commitPattern = regexp.MustCompile("^[0-9a-f]{40,64}$")
)

func credentialName(name string) bool {
	base := path.Base(name)
	return slices.Contains(credentialNames, base) || strings.HasPrefix(base, ".env.")
}

func secretFindings(content []byte) []string {
	var found []string
	for _, rule := range secretPatterns {
		for _, match := range rule.pattern.FindAllIndex(content, -1) {
			start, end := match[0], match[1]
			if start > 0 && strings.IndexByte(rule.before, content[start-1]) >= 0 {
				continue
			}
			if end < len(content) && strings.IndexByte(rule.after, content[end]) >= 0 {
				continue
			}
			if rule.exclude != nil && rule.exclude.Match(content[start:end]) {
				continue
			}
			found = append(found, rule.name)
			break
		}
	}
	slices.Sort(found)
	return found
}

func jsonSecretFields(document any, location string) []string {
	var found []string
	switch value := document.(type) {
	case *jsonObject:
		for _, key := range value.keys {
			child := value.values[key]
			where := key
			if location != "" {
				where = location + "." + key
			}
			normalized := strings.ReplaceAll(strings.ToLower(key), "-", "_")
			if text, ok := child.(string); ok && slices.Contains(secretKeys, normalized) &&
				utf8.RuneCountInString(text) >= 16 && !envKey.MatchString(text) &&
				!strings.HasPrefix(text, "$") && !strings.HasPrefix(text, "!") {
				found = append(found, where)
			}
			found = append(found, jsonSecretFields(child, where)...)
		}
	case []any:
		for index, child := range value {
			found = append(found, jsonSecretFields(child, fmt.Sprintf("%s[%d]", location, index))...)
		}
	}
	return found
}

func harnessGit(dir string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", append([]string{"-C", dir}, args...)...)
	for _, entry := range os.Environ() {
		if !strings.HasPrefix(entry, "GIT_") {
			cmd.Env = append(cmd.Env, entry)
		}
	}
	return cmd.Output()
}

func harnessArchive(dir string) ([]byte, string, error) {
	if _, err := os.Stat(filepath.Join(dir, ".git")); err != nil {
		return nil, "", fmt.Errorf("pi-acp-harness %s is not a Git checkout (set build.pi_acp_harness in silo.yaml)", dir)
	}
	status, err := harnessGit(dir, "status", "--porcelain", "--untracked-files=no")
	if err != nil {
		return nil, "", fmt.Errorf("pi-acp-harness %s: git status failed", dir)
	}
	if len(bytes.TrimSpace(status)) != 0 {
		return nil, "", fmt.Errorf("pi-acp-harness %s has uncommitted changes; commit or stash them before silo build", dir)
	}
	head, err := harnessGit(dir, "rev-parse", "HEAD")
	commit := strings.TrimSpace(string(head))
	if err != nil || !commitPattern.MatchString(commit) {
		return nil, "", fmt.Errorf("pi-acp-harness %s: no HEAD commit", dir)
	}
	archive, err := harnessGit(dir, "archive", "--format=tar", commit)
	if err != nil {
		return nil, "", fmt.Errorf("pi-acp-harness %s: git archive failed", dir)
	}
	reader := tar.NewReader(bytes.NewReader(archive))
	for {
		member, err := reader.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, "", err
		}
		if credentialName(strings.TrimSuffix(member.Name, "/")) {
			return nil, "", fmt.Errorf("pi-acp-harness archive contains a credential-named file: %s", member.Name)
		}
		if member.Typeflag == tar.TypeReg {
			content, err := io.ReadAll(reader)
			if err != nil {
				return nil, "", err
			}
			if hits := secretFindings(content); len(hits) > 0 {
				return nil, "", fmt.Errorf("pi-acp-harness %s matches a token pattern (%s)", member.Name, strings.Join(hits, ", "))
			}
		}
	}
	return archive, commit, nil
}

func CheckOrgContext(root string) error {
	return filepath.WalkDir(root, func(file string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		relative, err := filepath.Rel(root, file)
		if err != nil {
			return err
		}
		if credentialName(relative) {
			return fmt.Errorf("%s: credential-named file", relative)
		}
		data, _, err := primitives.ReadFile(file, primitives.MaxFile)
		if err != nil {
			return err
		}
		if hits := secretFindings(data); len(hits) > 0 {
			return fmt.Errorf("%s: matches %s", relative, strings.Join(hits, ", "))
		}
		return nil
	})
}
