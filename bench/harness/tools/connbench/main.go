// connbench is a small load generator for the part of the TLS cost that warp cannot isolate:
// a new connection for every request, and bare handshakes. It also reports which key exchange
// group was negotiated on every connection, so a "hybrid" run cannot silently be classical.
//
//	connbench probe -addr 127.0.0.1:19431 -ca ca.pem [-groups x25519|hybrid|default]
//	connbench hs    -addr ... -ca ... -groups hybrid -c 64 -d 15 -warmup 3 [-resume]
//	connbench req   -url https://127.0.0.1:19431/bucket/obj?X-Amz-... -ca ... -groups hybrid -c 16 -d 15
//
// Results are one JSON object on stdout. Requires Go 1.25 (ConnectionState.CurveID).
package main

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

var curveNames = map[tls.CurveID]string{
	tls.X25519:         "X25519",
	tls.CurveP256:      "secp256r1",
	tls.CurveP384:      "secp384r1",
	tls.X25519MLKEM768: "X25519MLKEM768",
}

func curveName(id tls.CurveID) string {
	if n, ok := curveNames[id]; ok {
		return n
	}
	return fmt.Sprintf("0x%04x", uint16(id))
}

func groupList(name string) []tls.CurveID {
	switch name {
	case "x25519":
		return []tls.CurveID{tls.X25519}
	case "hybrid":
		return []tls.CurveID{tls.X25519MLKEM768, tls.X25519}
	case "default", "":
		return nil
	}
	fmt.Fprintf(os.Stderr, "unknown -groups %q (x25519, hybrid, default)\n", name)
	os.Exit(2)
	return nil
}

func tlsConfig(caFile, groups string, cache tls.ClientSessionCache) *tls.Config {
	cfg := &tls.Config{
		ServerName:         "localhost",
		MinVersion:         tls.VersionTLS13,
		CurvePreferences:   groupList(groups),
		ClientSessionCache: cache,
	}
	if caFile != "" {
		pem, err := os.ReadFile(caFile)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
		pool := x509.NewCertPool()
		pool.AppendCertsFromPEM(pem)
		cfg.RootCAs = pool
	}
	return cfg
}

type countConn struct {
	net.Conn
	in, out atomic.Int64
}

func (c *countConn) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	c.in.Add(int64(n))
	return n, err
}

func (c *countConn) Write(b []byte) (int, error) {
	n, err := c.Conn.Write(b)
	c.out.Add(int64(n))
	return n, err
}

func pct(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	rank := int(p/100*float64(len(sorted)) + 0.999999)
	if rank < 1 {
		rank = 1
	}
	if rank > len(sorted) {
		rank = len(sorted)
	}
	return sorted[rank-1]
}

type sample struct {
	at       time.Time
	total    float64 // ms, whole operation
	hs       float64 // ms, handshake only (hs mode)
	in, out  int64   // bytes during the handshake
	group    string
	resumed  bool
	failed   bool
	respBody int64
}

type collector struct {
	mu      sync.Mutex
	samples []sample
}

func (c *collector) add(s sample) {
	c.mu.Lock()
	c.samples = append(c.samples, s)
	c.mu.Unlock()
}

func summarize(c *collector, start time.Time, warmup, dur time.Duration, mode string) map[string]any {
	lo, hi := start.Add(warmup), start.Add(warmup+dur)
	var tot, hs []float64
	var in, out, body int64
	groups := map[string]int{}
	var ok, failed, resumed int
	for _, s := range c.samples {
		if s.at.Before(lo) || s.at.After(hi) {
			continue
		}
		if s.failed {
			failed++
			continue
		}
		ok++
		tot = append(tot, s.total)
		hs = append(hs, s.hs)
		in += s.in
		out += s.out
		body += s.respBody
		groups[s.group]++
		if s.resumed {
			resumed++
		}
	}
	sort.Float64s(tot)
	sort.Float64s(hs)
	res := map[string]any{
		"tool": "connbench", "mode": mode, "window_s": dur.Seconds(),
		"ops": ok, "ops_per_s": float64(ok) / dur.Seconds(), "errors": failed,
		"resumed": resumed, "groups": groups, "bytes": body,
		"lat_p50_ms": pct(tot, 50), "lat_p90_ms": pct(tot, 90), "lat_p99_ms": pct(tot, 99), "lat_p999_ms": pct(tot, 99.9),
		"window_epoch": []float64{float64(lo.UnixNano()) / 1e9, float64(hi.UnixNano()) / 1e9},
	}
	if mode == "hs" {
		res["hs_p50_ms"] = pct(hs, 50)
		res["hs_p90_ms"] = pct(hs, 90)
		res["hs_p99_ms"] = pct(hs, 99)
		res["hs_p999_ms"] = pct(hs, 99.9)
		if ok > 0 {
			res["hs_bytes_client_to_server"] = float64(out) / float64(ok)
			res["hs_bytes_server_to_client"] = float64(in) / float64(ok)
		}
	}
	return res
}

func runWorkers(c int, start time.Time, end time.Time, fn func(w int) sample, col *collector) {
	var wg sync.WaitGroup
	for w := 0; w < c; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			for time.Now().Before(end) {
				col.add(fn(w))
			}
		}(w)
	}
	wg.Wait()
	_ = start
}

func probe(args []string) {
	fs := flag.NewFlagSet("probe", flag.ExitOnError)
	addr := fs.String("addr", "", "host:port")
	ca := fs.String("ca", "", "CA file")
	groups := fs.String("groups", "default", "x25519, hybrid or default (default honors GODEBUG like warp does)")
	_ = fs.Parse(args)
	conn, err := tls.Dial("tcp", *addr, tlsConfig(*ca, *groups, nil))
	if err != nil {
		fmt.Println(`{"error":"` + err.Error() + `"}`)
		os.Exit(1)
	}
	defer conn.Close()
	st := conn.ConnectionState()
	_ = json.NewEncoder(os.Stdout).Encode(map[string]any{
		"group": curveName(st.CurveID), "version": tls.VersionName(st.Version),
		"cipher": tls.CipherSuiteName(st.CipherSuite),
	})
}

func hsMode(args []string) {
	fs := flag.NewFlagSet("hs", flag.ExitOnError)
	addr := fs.String("addr", "", "host:port")
	ca := fs.String("ca", "", "CA file")
	groups := fs.String("groups", "hybrid", "x25519, hybrid or default")
	conc := fs.Int("c", 16, "concurrent workers")
	dur := fs.Int("d", 15, "measured seconds")
	warm := fs.Int("warmup", 3, "warmup seconds")
	resume := fs.Bool("resume", false, "reuse TLS sessions")
	path := fs.String("path", "/health/ready", "request path after the handshake")
	_ = fs.Parse(args)
	caches := make([]tls.ClientSessionCache, *conc)
	for i := range caches {
		if *resume {
			caches[i] = tls.NewLRUClientSessionCache(4)
		}
	}
	start := time.Now()
	end := start.Add(time.Duration(*warm+*dur) * time.Second)
	col := &collector{}
	runWorkers(*conc, start, end, func(w int) sample {
		t0 := time.Now()
		raw, err := net.DialTimeout("tcp", *addr, 10*time.Second)
		if err != nil {
			return sample{at: t0, failed: true}
		}
		cc := &countConn{Conn: raw}
		cfg := tlsConfig(*ca, *groups, caches[w])
		tc := tls.Client(cc, cfg)
		_ = tc.SetDeadline(time.Now().Add(15 * time.Second))
		th := time.Now()
		if err := tc.Handshake(); err != nil {
			_ = raw.Close()
			return sample{at: t0, failed: true}
		}
		hsMs := float64(time.Since(th).Microseconds()) / 1000
		st := tc.ConnectionState()
		in, out := cc.in.Load(), cc.out.Load()
		// One tiny request, so the server's session tickets are read and the connection ends cleanly.
		_, _ = fmt.Fprintf(tc, "GET %s HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", *path)
		n, _ := io.Copy(io.Discard, tc)
		_ = tc.Close()
		return sample{at: t0, total: float64(time.Since(t0).Microseconds()) / 1000, hs: hsMs, in: in, out: out,
			group: curveName(st.CurveID), resumed: st.DidResume, respBody: n}
	}, col)
	mode := "hs"
	_ = json.NewEncoder(os.Stdout).Encode(summarize(col, start, time.Duration(*warm)*time.Second, time.Duration(*dur)*time.Second, mode))
}

func reqMode(args []string) {
	fs := flag.NewFlagSet("req", flag.ExitOnError)
	url := fs.String("url", "", "full URL, presigned for S3")
	ca := fs.String("ca", "", "CA file")
	groups := fs.String("groups", "hybrid", "x25519, hybrid or default")
	conc := fs.Int("c", 16, "concurrent workers")
	dur := fs.Int("d", 15, "measured seconds")
	warm := fs.Int("warmup", 3, "warmup seconds")
	_ = fs.Parse(args)
	tr := &http.Transport{
		DisableKeepAlives: true, // a new TCP connection and TLS handshake for every request
		TLSClientConfig:   tlsConfig(*ca, *groups, nil),
		MaxIdleConns:      -1,
	}
	cl := &http.Client{Transport: tr, Timeout: 30 * time.Second}
	start := time.Now()
	end := start.Add(time.Duration(*warm+*dur) * time.Second)
	col := &collector{}
	runWorkers(*conc, start, end, func(w int) sample {
		t0 := time.Now()
		resp, err := cl.Get(*url)
		if err != nil {
			return sample{at: t0, failed: true}
		}
		n, _ := io.Copy(io.Discard, resp.Body)
		_ = resp.Body.Close()
		if resp.StatusCode != 200 {
			return sample{at: t0, failed: true}
		}
		g := "none"
		if resp.TLS != nil {
			g = curveName(resp.TLS.CurveID)
		}
		return sample{at: t0, total: float64(time.Since(t0).Microseconds()) / 1000, group: g, respBody: n}
	}, col)
	_ = json.NewEncoder(os.Stdout).Encode(summarize(col, start, time.Duration(*warm)*time.Second, time.Duration(*dur)*time.Second, "req"))
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: connbench probe|hs|req [flags]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "probe":
		probe(os.Args[2:])
	case "hs":
		hsMode(os.Args[2:])
	case "req":
		reqMode(os.Args[2:])
	default:
		fmt.Fprintln(os.Stderr, "unknown mode", os.Args[1])
		os.Exit(2)
	}
}
