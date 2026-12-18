package pisource

import (
	"errors"
	"fmt"
	"path"
	"strconv"
	"strings"
	"unicode/utf8"
)

const maxNumberDigits = 16

var specialSchemes = map[string]int{
	"http:":  80,
	"https:": 443,
	"ws:":    80,
	"wss:":   443,
	"ftp:":   21,
}

type hostInfo struct {
	domain    string
	protocols []string
}

var hosts = map[string]hostInfo{
	"github":    {domain: "github.com", protocols: []string{"git:", "http:", "git+ssh:", "git+https:", "ssh:", "https:"}},
	"bitbucket": {domain: "bitbucket.org", protocols: []string{"git+ssh:", "git+https:", "ssh:", "https:"}},
	"gitlab":    {domain: "gitlab.com", protocols: []string{"git+ssh:", "git+https:", "ssh:", "https:"}},
	"gist":      {domain: "gist.github.com", protocols: []string{"git:", "git+ssh:", "git+https:", "ssh:", "https:"}},
	"sourcehut": {domain: "git.sr.ht", protocols: []string{"git+ssh:", "https:"}},
}

var byDomain = map[string]string{
	"github.com":      "github",
	"bitbucket.org":   "bitbucket",
	"gitlab.com":      "gitlab",
	"gist.github.com": "gist",
	"git.sr.ht":       "sourcehut",
}

var errURI = errors.New("uri error")

func isSafeChar(b byte) bool {
	if (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') {
		return true
	}
	switch b {
	case '.', '_', '~', ':', '/', '@', '#', '%', '+', '!', '$', '&', '\'', '(', ')', '*', ',', ';', '=', '?', '-':
		return true
	}
	return false
}

func safeBeforeQuery(s string) bool {
	i := 0
	for i < len(s) && isSafeChar(s[i]) {
		i++
	}
	if i == len(s) {
		return true
	}
	if s[i] != '[' {
		return false
	}
	if i > 0 && s[i-1] != '/' && s[i-1] != '@' {
		return false
	}
	i++
	start := i
	for i < len(s) {
		c := s[i]
		if (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') || c == ':' || c == '.' {
			i++
			continue
		}
		break
	}
	if i == start || i >= len(s) || s[i] != ']' {
		return false
	}
	i++
	if i < len(s) && s[i] != ':' && s[i] != '/' {
		return false
	}
	for i < len(s) {
		if !isSafeChar(s[i]) {
			return false
		}
		i++
	}
	return true
}

func safeFromQuery(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !isSafeChar(c) && c != '[' && c != ']' {
			return false
		}
	}
	return true
}

func hexVal(b byte) (byte, bool) {
	switch {
	case b >= '0' && b <= '9':
		return b - '0', true
	case b >= 'a' && b <= 'f':
		return b - 'a' + 10, true
	case b >= 'A' && b <= 'F':
		return b - 'A' + 10, true
	}
	return 0, false
}

func decodeURIComponent(value string) (string, error) {
	if !strings.ContainsRune(value, '%') {
		return value, nil
	}
	out := make([]byte, 0, len(value))
	for i := 0; i < len(value); i++ {
		if value[i] == '%' {
			if i+2 >= len(value) {
				return "", errURI
			}
			hi, ok1 := hexVal(value[i+1])
			lo, ok2 := hexVal(value[i+2])
			if !ok1 || !ok2 {
				return "", errURI
			}
			out = append(out, (hi<<4)|lo)
			i += 2
		} else {
			out = append(out, value[i])
		}
	}
	if !utf8.Valid(out) {
		return "", errURI
	}
	return string(out), nil
}

func parseIPv4Number(part string) (uint64, bool) {
	base := 10
	digits := part
	if len(part) >= 2 && (part[:2] == "0x" || part[:2] == "0X") {
		digits, base = part[2:], 16
	} else if len(part) > 1 && part[0] == '0' {
		digits, base = part[1:], 8
	}
	if digits == "" {
		return 0, true
	}
	for i := 0; i < len(digits); i++ {
		c := digits[i]
		ok := false
		switch base {
		case 16:
			ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
		case 8:
			ok = c >= '0' && c <= '7'
		case 10:
			ok = c >= '0' && c <= '9'
		}
		if !ok {
			return 0, false
		}
	}
	digits = strings.TrimLeft(digits, "0")
	if digits == "" {
		digits = "0"
	}
	if len(digits) > maxNumberDigits {
		return 1 << 33, true
	}
	v, err := strconv.ParseUint(digits, base, 64)
	if err != nil {
		return 1 << 33, true
	}
	return v, true
}

func endsInNumber(host string) bool {
	parts := strings.Split(host, ".")
	if parts[len(parts)-1] == "" {
		if len(parts) == 1 {
			return false
		}
		parts = parts[:len(parts)-1]
	}
	last := parts[len(parts)-1]
	if last == "" {
		return false
	}
	allDigits := true
	for i := 0; i < len(last); i++ {
		if last[i] < '0' || last[i] > '9' {
			allDigits = false
			break
		}
	}
	if allDigits {
		return true
	}
	_, ok := parseIPv4Number(last)
	return ok
}

func parseIPv4(host string) (string, bool) {
	parts := strings.Split(host, ".")
	if parts[len(parts)-1] == "" && len(parts) > 1 {
		parts = parts[:len(parts)-1]
	}
	if len(parts) > 4 {
		return "", false
	}
	nums := make([]uint64, len(parts))
	for i, p := range parts {
		if p == "" {
			return "", false
		}
		n, ok := parseIPv4Number(p)
		if !ok {
			return "", false
		}
		nums[i] = n
	}
	for i := 0; i < len(nums)-1; i++ {
		if nums[i] > 255 {
			return "", false
		}
	}
	limit := uint64(1) << (8 * (5 - len(nums)))
	if nums[len(nums)-1] >= limit {
		return "", false
	}
	addr := nums[len(nums)-1]
	for i := 0; i < len(nums)-1; i++ {
		addr += nums[i] << (8 * (3 - i))
	}
	return fmt.Sprintf("%d.%d.%d.%d", (addr>>24)&255, (addr>>16)&255, (addr>>8)&255, addr&255), true
}

func parseIPv6(text string) (string, bool) {
	var address [8]uint16
	piece := 0
	compress := -1
	i, n := 0, len(text)
	if strings.HasPrefix(text, ":") {
		if !strings.HasPrefix(text, "::") {
			return "", false
		}
		i, piece = 2, 1
		compress = piece
	}
	for i < n {
		if piece == 8 {
			return "", false
		}
		if text[i] == ':' {
			if compress != -1 {
				return "", false
			}
			i++
			piece++
			compress = piece
			continue
		}
		var value uint16
		length := 0
		for length < 4 && i < n {
			hv, ok := hexVal(text[i])
			if !ok {
				break
			}
			value = value*16 + uint16(hv)
			i++
			length++
		}
		if i < n && text[i] == '.' {
			if length == 0 || piece > 6 {
				return "", false
			}
			i -= length
			seen := 0
			for i < n {
				if seen > 0 {
					if text[i] != '.' || seen >= 4 {
						return "", false
					}
					i++
				}
				if i >= n || text[i] < '0' || text[i] > '9' {
					return "", false
				}
				octet := -1
				for i < n && text[i] >= '0' && text[i] <= '9' {
					if octet == 0 {
						return "", false
					}
					d := int(text[i] - '0')
					if octet == -1 {
						octet = d
					} else {
						octet = octet*10 + d
					}
					if octet > 255 {
						return "", false
					}
					i++
				}
				address[piece] = address[piece]*256 + uint16(octet)
				seen++
				if seen == 2 || seen == 4 {
					piece++
				}
			}
			if seen != 4 {
				return "", false
			}
			break
		}
		if i < n && text[i] == ':' {
			i++
			if i >= n {
				return "", false
			}
		} else if i < n {
			return "", false
		}
		address[piece] = value
		piece++
	}
	if compress != -1 {
		swaps := piece - compress
		piece = 7
		for piece != 0 && swaps != 0 {
			address[piece], address[compress+swaps-1] = address[compress+swaps-1], address[piece]
			piece--
			swaps--
		}
	} else if piece != 8 {
		return "", false
	}
	best, bestLen, start := -1, 1, -1
	for j := 0; j <= 8; j++ {
		if j < 8 && address[j] == 0 {
			if start == -1 {
				start = j
			}
		} else if start != -1 {
			if j-start > bestLen {
				best, bestLen = start, j-start
			}
			start = -1
		}
	}
	if best == -1 {
		var parts [8]string
		for j, p := range address {
			parts[j] = strconv.FormatUint(uint64(p), 16)
		}
		return "[" + strings.Join(parts[:], ":") + "]", true
	}
	var head, tail []string
	for j := 0; j < best; j++ {
		head = append(head, strconv.FormatUint(uint64(address[j]), 16))
	}
	for j := best + bestLen; j < 8; j++ {
		tail = append(tail, strconv.FormatUint(uint64(address[j]), 16))
	}
	return "[" + strings.Join(head, ":") + "::" + strings.Join(tail, ":") + "]", true
}

func isForbiddenHostChar(c byte, allowPercent bool) bool {
	if c == '%' && allowPercent {
		return false
	}
	switch c {
	case ' ', '#', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|', '%':
		return true
	}
	return false
}

func parseHost(host string, special bool) (string, bool) {
	if strings.HasPrefix(host, "[") {
		if !strings.HasSuffix(host, "]") {
			return "", false
		}
		return parseIPv6(host[1 : len(host)-1])
	}
	for i := 0; i < len(host); i++ {
		if isForbiddenHostChar(host[i], true) {
			return "", false
		}
	}
	if !special {
		return host, true
	}
	decoded, err := decodeURIComponent(host)
	if err != nil {
		return "", false
	}
	decoded = strings.ToLower(decoded)
	if decoded == "" {
		return "", false
	}
	for i := 0; i < len(decoded); i++ {
		if isForbiddenHostChar(decoded[i], false) {
			return "", false
		}
	}
	if endsInNumber(decoded) {
		return parseIPv4(decoded)
	}
	return decoded, true
}

type parsedURL struct {
	protocol    string
	username    string
	password    string
	hostname    string
	port        string
	pathname    string
	hash        string
	authority   bool
	hasFragment bool
	fragment    string
	hasQuery    bool
	query       string
}

func parseURL(value string) (*parsedURL, bool) {
	colon := strings.IndexByte(value, ':')
	if colon <= 0 {
		return nil, false
	}
	scheme := value[:colon]
	if !((scheme[0] >= 'A' && scheme[0] <= 'Z') || (scheme[0] >= 'a' && scheme[0] <= 'z')) {
		return nil, false
	}
	for i := 1; i < len(scheme); i++ {
		c := scheme[i]
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '.' || c == '-') {
			return nil, false
		}
	}
	protocol := strings.ToLower(scheme) + ":"
	rest := value[colon+1:]
	defaultPort, special := specialSchemes[protocol]

	var fragment string
	hasHash := false
	if idx := strings.IndexByte(rest, '#'); idx >= 0 {
		hasHash = true
		fragment = rest[idx+1:]
		rest = rest[:idx]
	}
	var query string
	hasQuery := false
	if idx := strings.IndexByte(rest, '?'); idx >= 0 {
		hasQuery = true
		query = rest[idx+1:]
		rest = rest[:idx]
	}
	if hasQuery && special {
		query = strings.ReplaceAll(query, "'", "%27")
	}
	hash := ""
	if hasHash && fragment != "" {
		hash = "#" + fragment
	}
	u := &parsedURL{
		protocol:    protocol,
		hash:        hash,
		hasFragment: hasHash,
		fragment:    fragment,
		hasQuery:    hasQuery,
		query:       query,
	}
	if special {
		rest = strings.TrimLeft(rest, "/")
	} else if strings.HasPrefix(rest, "//") {
		rest = rest[2:]
	} else {
		if strings.HasPrefix(rest, "/") {
			u.pathname = normalizePath(rest)
		} else {
			u.pathname = rest
		}
		return u, true
	}
	u.authority = true
	authority, pathPart, hasSlash := strings.Cut(rest, "/")
	var hostport string
	if idx := strings.LastIndexByte(authority, '@'); idx >= 0 {
		userinfo := authority[:idx]
		hostport = authority[idx+1:]
		u.username, u.password, _ = strings.Cut(userinfo, ":")
	} else {
		hostport = authority
	}
	bracketEnd := -1
	if strings.HasPrefix(hostport, "[") {
		bracketEnd = strings.IndexByte(hostport, ']')
	}
	colonAt := -1
	if bracketEnd+1 < len(hostport) {
		if rel := strings.IndexByte(hostport[bracketEnd+1:], ':'); rel >= 0 {
			colonAt = bracketEnd + 1 + rel
		}
	}
	host := hostport
	if colonAt >= 0 {
		host = hostport[:colonAt]
		port := hostport[colonAt+1:]
		for i := 0; i < len(port); i++ {
			if port[i] < '0' || port[i] > '9' {
				return nil, false
			}
		}
		if port != "" {
			port = strings.TrimLeft(port, "0")
			if port == "" {
				port = "0"
			}
			if len(port) > maxNumberDigits {
				return nil, false
			}
			pnum, err := strconv.Atoi(port)
			if err != nil || pnum > 65535 {
				return nil, false
			}
			if special && defaultPort == pnum {
				port = ""
			}
		}
		u.port = port
	}
	parsedHost, ok := parseHost(host, special)
	if !ok {
		return nil, false
	}
	u.hostname = parsedHost
	if hasSlash {
		u.pathname = normalizePath("/" + pathPart)
	} else if special {
		u.pathname = "/"
	}
	return u, true
}

func normalizePath(p string) string {
	var segments []string
	parts := strings.Split(p[1:], "/")
	for i, segment := range parts {
		last := i == len(parts)-1
		low := strings.ToLower(segment)
		switch low {
		case "..", ".%2e", "%2e.", "%2e%2e":
			if len(segments) > 0 {
				segments = segments[:len(segments)-1]
			}
			if last {
				segments = append(segments, "")
			}
		case ".", "%2e":
			if last {
				segments = append(segments, "")
			}
		default:
			segments = append(segments, segment)
		}
	}
	return "/" + strings.Join(segments, "/")
}

func (u *parsedURL) serialize() string {
	q := ""
	if u.hasQuery {
		q = "?" + u.query
	}
	f := ""
	if u.hasFragment {
		f = "#" + u.fragment
	}
	if !u.authority {
		return u.protocol + u.pathname + q + f
	}
	userinfo := ""
	if u.username != "" || u.password != "" {
		userinfo = u.username
		if u.password != "" {
			userinfo += ":" + u.password
		}
		userinfo += "@"
	}
	port := ""
	if u.port != "" {
		port = ":" + u.port
	}
	return u.protocol + "//" + userinfo + u.hostname + port + u.pathname + q + f
}

func lastIndexBefore(value string, ch byte, before byte) int {
	start := strings.IndexByte(value, before)
	if start < 0 {
		return strings.LastIndexByte(value, ch)
	}
	return strings.LastIndexByte(value[:start+1], ch)
}

func isKnownProtocol(proto string) bool {
	switch proto {
	case "git+ssh:", "ssh:", "git+https:", "git:", "http:", "https:", "git+http:":
		return true
	}
	if strings.HasSuffix(proto, ":") {
		_, ok := hosts[proto[:len(proto)-1]]
		return ok
	}
	return false
}

func correctProtocol(arg string) string {
	firstColon := strings.IndexByte(arg, ':')
	proto := arg[:firstColon+1]
	if isKnownProtocol(proto) {
		return arg
	}
	if firstColon > -1 && firstColon+3 <= len(arg) && arg[firstColon:firstColon+3] == "://" {
		return arg
	}
	firstAt := strings.IndexByte(arg, '@')
	if firstAt > -1 {
		if firstAt > firstColon {
			return "git+ssh://" + arg
		}
		return arg
	}
	return arg[:firstColon+1] + "//" + arg[firstColon+1:]
}

func correctURL(giturl string) string {
	firstAt := lastIndexBefore(giturl, '@', '#')
	lastColon := lastIndexBefore(giturl, ':', '#')
	if lastColon > firstAt {
		giturl = giturl[:lastColon] + "/" + giturl[lastColon+1:]
	}
	if lastIndexBefore(giturl, ':', '#') == -1 && !strings.Contains(giturl, "//") {
		giturl = "git+ssh://" + giturl
	}
	return giturl
}

func isGitHubShorthand(arg string) bool {
	firstHash := strings.IndexByte(arg, '#')
	firstSlash := strings.IndexByte(arg, '/')
	secondSlash := -1
	if firstSlash >= 0 {
		if rel := strings.IndexByte(arg[firstSlash+1:], '/'); rel >= 0 {
			secondSlash = firstSlash + 1 + rel
		}
	}
	firstColon := strings.IndexByte(arg, ':')
	firstAt := strings.IndexByte(arg, '@')
	onlyAfterHash := func(index int) bool {
		return index == -1 || (firstHash > -1 && index > firstHash)
	}
	endsOK := false
	if firstHash > -1 {
		endsOK = firstHash > 0 && arg[firstHash-1] != '/'
	} else {
		endsOK = !strings.HasSuffix(arg, "/")
	}
	return firstSlash > 0 && endsOK && !strings.HasPrefix(arg, ".") &&
		onlyAfterHash(firstAt) && onlyAfterHash(firstColon) && onlyAfterHash(secondSlash)
}

func jsSplitLimit(value, sep string, limit int) []string {
	parts := strings.Split(value, sep)
	if len(parts) > limit {
		parts = parts[:limit]
	}
	for len(parts) < limit {
		parts = append(parts, "")
	}
	return parts
}

func extractHosted(name string, u *parsedURL) (user, project, committish string, hasCommit bool, ok bool) {
	p := u.pathname
	rawCommit := ""
	if u.hash != "" {
		rawCommit = u.hash[1:]
	}
	if name == "github" {
		parts := jsSplitLimit(p, "/", 5)
		user, project, kind, treeRef := parts[1], parts[2], parts[3], parts[4]
		if kind != "" && kind != "tree" {
			return "", "", "", false, false
		}
		if kind == "" {
			treeRef = rawCommit
			hasCommit = true
		} else {
			hasCommit = treeRef != ""
		}
		project = strings.TrimSuffix(project, ".git")
		if user == "" || project == "" {
			return "", "", "", false, false
		}
		return user, project, treeRef, hasCommit, true
	}
	if name == "gitlab" {
		if len(p) > 0 {
			p = p[1:]
		}
		if strings.Contains(p, "/-/") || strings.Contains(p, "/archive.tar.gz") {
			return "", "", "", false, false
		}
		segments := strings.Split(p, "/")
		project = segments[len(segments)-1]
		segments = segments[:len(segments)-1]
		project = strings.TrimSuffix(project, ".git")
		user = strings.Join(segments, "/")
		if user == "" || project == "" {
			return "", "", "", false, false
		}
		return user, project, rawCommit, true, true
	}
	parts := jsSplitLimit(p, "/", 4)
	user, project, aux := parts[1], parts[2], parts[3]
	if name == "gist" {
		if aux == "raw" {
			return "", "", "", false, false
		}
		if project == "" {
			if user == "" {
				return "", "", "", false, false
			}
			project, user = user, ""
		}
		project = strings.TrimSuffix(project, ".git")
		return user, project, rawCommit, true, true
	}
	reject := "archive"
	if name == "bitbucket" {
		reject = "get"
	}
	if aux == reject {
		return "", "", "", false, false
	}
	project = strings.TrimSuffix(project, ".git")
	if user == "" || project == "" {
		return "", "", "", false, false
	}
	return user, project, rawCommit, true, true
}

func containsString(list []string, target string) bool {
	for _, s := range list {
		if s == target {
			return true
		}
	}
	return false
}

type hostedResult struct {
	domain     string
	user       string
	hasUser    bool
	project    string
	committish string
}

func hosted(giturl string) (*hostedResult, bool) {
	if giturl == "" {
		return nil, false
	}
	corrected := giturl
	if isGitHubShorthand(giturl) {
		corrected = "github:" + giturl
	}
	withProtocol := correctProtocol(corrected)
	u, ok := parseURL(withProtocol)
	if !ok {
		u, ok = parseURL(correctURL(withProtocol))
		if !ok {
			return nil, false
		}
	}
	protoName := strings.TrimSuffix(u.protocol, ":")
	shortcut := ""
	if _, isHost := hosts[protoName]; isHost {
		shortcut = protoName
	}
	hostname := strings.TrimPrefix(u.hostname, "www.")
	name := shortcut
	if name == "" {
		name = byDomain[hostname]
	}
	if name == "" {
		return nil, false
	}
	var user, project, committish string
	var hasUser bool
	if shortcut != "" {
		pathname := strings.TrimPrefix(u.pathname, "/")
		if at := strings.IndexByte(pathname, '@'); at > -1 {
			pathname = pathname[at+1:]
		}
		if idx := strings.LastIndexByte(pathname, '/'); idx >= 0 {
			uDec, err := decodeURIComponent(pathname[:idx])
			if err != nil {
				return nil, false
			}
			user = uDec
			hasUser = user != ""
			project, err = decodeURIComponent(pathname[idx+1:])
			if err != nil {
				return nil, false
			}
		} else {
			var err error
			project, err = decodeURIComponent(pathname)
			if err != nil {
				return nil, false
			}
		}
		project = strings.TrimSuffix(project, ".git")
		if u.hash != "" {
			cDec, err := decodeURIComponent(u.hash[1:])
			if err != nil {
				return nil, false
			}
			committish = cDec
		}
	} else {
		info := hosts[name]
		if !containsString(info.protocols, u.protocol) {
			return nil, false
		}
		rawUser, rawProject, rawCommit, hasCommit, ok := extractHosted(name, u)
		if !ok {
			return nil, false
		}
		if rawUser != "" {
			uDec, err := decodeURIComponent(rawUser)
			if err != nil {
				return nil, false
			}
			user = uDec
			hasUser = user != ""
		}
		pDec, err := decodeURIComponent(rawProject)
		if err != nil {
			return nil, false
		}
		project = pDec
		if !hasCommit {
			committish = "undefined"
		} else {
			cDec, err := decodeURIComponent(rawCommit)
			if err != nil {
				return nil, false
			}
			committish = cDec
		}
	}
	return &hostedResult{
		domain:     hosts[name].domain,
		user:       user,
		hasUser:    hasUser,
		project:    project,
		committish: committish,
	}, true
}

func splitSCP(raw string) (host, rest string, ok bool) {
	if !strings.HasPrefix(raw, "git@") {
		return "", "", false
	}
	afterAt := raw[4:]
	colon := strings.IndexByte(afterAt, ':')
	if colon <= 0 || colon+1 >= len(afterAt) {
		return "", "", false
	}
	return afterAt[:colon], afterAt[colon+1:], true
}

func splitRef(raw string) (string, string) {
	if host, rest, ok := splitSCP(raw); ok {
		repoPath, ref, hasAt := strings.Cut(rest, "@")
		if !hasAt || repoPath == "" || ref == "" {
			return raw, ""
		}
		return "git@" + host + ":" + repoPath, ref
	}
	if strings.Contains(raw, "://") {
		parsed, ok := parseURL(raw)
		if !ok {
			return raw, ""
		}
		trimmed := strings.TrimLeft(parsed.pathname, "/")
		repoPath, ref, hasAt := strings.Cut(trimmed, "@")
		if !hasAt || repoPath == "" || ref == "" {
			return raw, ""
		}
		if parsed.authority {
			parsed.pathname = normalizePath("/" + repoPath)
		} else {
			parsed.pathname = "/" + repoPath
		}
		return strings.TrimSuffix(parsed.serialize(), "/"), ref
	}
	host, rest, hasSlash := strings.Cut(raw, "/")
	if !hasSlash {
		return raw, ""
	}
	repoPath, ref, hasAt := strings.Cut(rest, "@")
	if !hasAt || repoPath == "" || ref == "" {
		return raw, ""
	}
	return host + "/" + repoPath, ref
}

func unsafeComponent(value string, allowSlash bool) bool {
	decoded, err := decodeURIComponent(value)
	if err != nil {
		return true
	}
	for _, candidate := range []string{value, decoded} {
		if strings.ContainsRune(candidate, 0) || strings.ContainsRune(candidate, '\\') || strings.HasPrefix(candidate, "/") {
			return true
		}
		if !allowSlash && strings.ContainsRune(candidate, '/') {
			return true
		}
		for _, part := range strings.Split(candidate, "/") {
			if part == ".." {
				return true
			}
		}
	}
	return false
}

func buildResult(host, p, ref string) (string, string, string, bool) {
	if strings.HasPrefix(p, "/") {
		return "", "", "", false
	}
	p = strings.TrimSuffix(p, ".git")
	p = strings.TrimLeft(p, "/")
	if host == "" || p == "" || len(strings.Split(p, "/")) < 2 {
		return "", "", "", false
	}
	if unsafeComponent(host, false) || unsafeComponent(p, true) {
		return "", "", "", false
	}
	return host, p, ref, true
}

func generic(raw string) (string, string, string, bool) {
	repo, ref := splitRef(raw)
	var host, p string
	if h, rest, ok := splitSCP(repo); ok {
		host, p = h, rest
	} else if strings.HasPrefix(repo, "https://") || strings.HasPrefix(repo, "http://") ||
		strings.HasPrefix(repo, "ssh://") || strings.HasPrefix(repo, "git://") {
		parsed, ok := parseURL(repo)
		if !ok {
			return "", "", "", false
		}
		host = parsed.hostname
		p = strings.TrimLeft(parsed.pathname, "/")
	} else {
		var hasSlash bool
		host, p, hasSlash = strings.Cut(repo, "/")
		if !hasSlash || (!strings.ContainsRune(host, '.') && host != "localhost") {
			return "", "", "", false
		}
	}
	return buildResult(host, p, ref)
}

func Parse(source string) (identity, relDir, ref string, ok bool) {
	trimmed := strings.TrimSpace(source)
	hasPrefix := strings.HasPrefix(trimmed, "git:")
	rawURL := trimmed
	if hasPrefix {
		rawURL = strings.TrimSpace(trimmed[4:])
	} else {
		low := strings.ToLower(rawURL)
		if !strings.HasPrefix(low, "https://") && !strings.HasPrefix(low, "http://") &&
			!strings.HasPrefix(low, "ssh://") && !strings.HasPrefix(low, "git://") {
			return "", "", "", false
		}
	}
	beforeQuery, fromQuery, _ := strings.Cut(rawURL, "?")
	if rawURL == "" || !safeBeforeQuery(beforeQuery) || !safeFromQuery(fromQuery) {
		return "", "", "", false
	}
	repo, refPart := splitRef(rawURL)
	var candidatesList [][]string
	if refPart != "" {
		candidatesList = [][]string{
			{repo + "#" + refPart, rawURL},
			{"https://" + repo + "#" + refPart, "https://" + rawURL},
		}
	} else {
		candidatesList = [][]string{
			{rawURL},
			{"https://" + rawURL},
		}
	}
	var host, p, r string
	var found bool
	for _, group := range candidatesList {
		for _, candidate := range group {
			info, ok := hosted(candidate)
			if !ok {
				continue
			}
			if refPart != "" && strings.ContainsRune(info.project, '@') {
				continue
			}
			user := "null"
			if info.hasUser {
				user = info.user
			}
			chosenRef := info.committish
			if chosenRef == "" {
				chosenRef = refPart
			}
			host, p, r, found = buildResult(info.domain, user+"/"+info.project, chosenRef)
			break
		}
		if found {
			break
		}
	}
	if !found {
		host, p, r, found = generic(rawURL)
	}
	if !found || strings.HasPrefix(r, "-") {
		return "", "", "", false
	}
	return "git:" + host + "/" + p, path.Clean(host + "/" + p), r, true
}
