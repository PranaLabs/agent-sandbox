// Command loadgen drives the PranaLabs agent-sandbox PoC's phase-2 scale tests.
//
//	loadgen create  create Sandboxes or SandboxClaims at once and time them to Ready
//	loadgen exec    drive Ready sandboxes through the router with the Ray load model
//	loadgen idle    sleep until killed; holds a node up without the sandboxd image
//
// Results go to stdout as lines prefixed "OBJECT ", "SAMPLE " and "SUMMARY "
// so that the run scripts can extract them from the Job's log. Everything else
// is progress.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"os"
	"os/signal"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/dynamic/dynamicinformer"
	"k8s.io/client-go/informers"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/cache"
	"k8s.io/client-go/tools/clientcmd"

	processv1 "sigs.k8s.io/agent-sandbox/packages/sandboxd/spec/process/v1"
)

const runLabel = "scale.pranalab.ai/run"

var (
	sandboxGVR  = schema.GroupVersionResource{Group: "agents.x-k8s.io", Version: "v1beta1", Resource: "sandboxes"}
	claimGVR    = schema.GroupVersionResource{Group: "extensions.agents.x-k8s.io", Version: "v1beta1", Resource: "sandboxclaims"}
	templateGVR = schema.GroupVersionResource{Group: "extensions.agents.x-k8s.io", Version: "v1beta1", Resource: "sandboxtemplates"}
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: loadgen create|exec|idle [flags]")
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	var err error
	switch os.Args[1] {
	case "create":
		err = runCreate(ctx, os.Args[2:])
	case "exec":
		err = runExec(ctx, os.Args[2:])
	case "idle":
		<-ctx.Done()
	default:
		err = fmt.Errorf("unknown command %q", os.Args[1])
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "loadgen:", err)
		os.Exit(1)
	}
}

func logf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "[%s] %s\n", time.Now().UTC().Format("15:04:05.000"), fmt.Sprintf(format, args...))
}

func emit(prefix string, v any) {
	b, _ := json.Marshal(v)
	fmt.Printf("%s %s\n", prefix, b)
}

func restConfig() (*rest.Config, error) {
	cfg, err := rest.InClusterConfig()
	if err != nil {
		cfg, err = clientcmd.NewNonInteractiveDeferredLoadingClientConfig(
			clientcmd.NewDefaultClientConfigLoadingRules(), &clientcmd.ConfigOverrides{}).ClientConfig()
		if err != nil {
			return nil, err
		}
	}
	// The create burst must not be throttled by the client itself; the
	// apiserver's APF is what the test observes.
	cfg.QPS = 1000
	cfg.Burst = 2000
	return cfg, nil
}

// ---------------------------------------------------------------- create

// objRecord holds one created object's timeline. Times are milliseconds after
// t0, the moment the first create call was issued.
type objRecord struct {
	Name         string  `json:"name"`
	CreateStart  float64 `json:"createStartMs"`
	CreateEnd    float64 `json:"createEndMs"`
	CreateErr    string  `json:"createErr,omitempty"`
	PodSeen      float64 `json:"podSeenMs,omitempty"`
	PodScheduled float64 `json:"podScheduledMs,omitempty"`
	PodReady     float64 `json:"podReadyMs,omitempty"`
	Node         string  `json:"node,omitempty"`
	Ready        float64 `json:"readyMs,omitempty"`
	LatencyMs    float64 `json:"latencyMs,omitempty"`
}

type tracker struct {
	mu    sync.Mutex
	t0    time.Time
	byObj map[string]*objRecord
	ready atomic.Int64
}

func (t *tracker) since() float64 { return float64(time.Since(t.t0).Microseconds()) / 1000 }

func conditionTrue(conds []any, typ string) bool {
	for _, c := range conds {
		m, ok := c.(map[string]any)
		if ok && m["type"] == typ && m["status"] == "True" {
			return true
		}
	}
	return false
}

func (t *tracker) onObject(obj any) {
	u, ok := obj.(*unstructured.Unstructured)
	if !ok {
		return
	}
	conds, _, _ := unstructured.NestedSlice(u.Object, "status", "conditions")
	if !conditionTrue(conds, "Ready") {
		return
	}
	now := t.since()
	t.mu.Lock()
	defer t.mu.Unlock()
	r := t.byObj[u.GetName()]
	if r != nil && r.Ready == 0 {
		r.Ready = now
		r.LatencyMs = now - r.CreateStart
		t.ready.Add(1)
	}
}

// onPod maps a Pod to its object. A Sandbox's Pod has the Sandbox's name. A
// claim's Pod is either a cold-started one with the claim's name or an
// adopted warm-pool Pod, which carries the claim name in a label once adopted.
func (t *tracker) onPod(obj any) {
	p, ok := obj.(*corev1.Pod)
	if !ok {
		return
	}
	now := t.since()
	t.mu.Lock()
	defer t.mu.Unlock()
	r := t.byObj[p.Name]
	if r == nil {
		r = t.byObj[p.Labels["agents.x-k8s.io/claim-name"]]
	}
	if r == nil {
		return
	}
	if r.PodSeen == 0 {
		r.PodSeen = now
	}
	if p.Spec.NodeName != "" && r.PodScheduled == 0 {
		r.PodScheduled = now
		r.Node = p.Spec.NodeName
	}
	if r.PodReady == 0 {
		for _, c := range p.Status.Conditions {
			if c.Type == corev1.PodReady && c.Status == corev1.ConditionTrue {
				r.PodReady = now
			}
		}
	}
}

func runCreate(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("create", flag.ExitOnError)
	kind := fs.String("kind", "sandbox", "sandbox or claim")
	n := fs.Int("n", 75, "number of objects to create at once")
	ns := fs.String("namespace", "sandbox-poc", "namespace")
	run := fs.String("run", "", "run ID; labels every object and names them <run>-<i>")
	tmpl := fs.String("template", "gvisor-tiny", "SandboxTemplate whose pod template the Sandboxes use")
	pool := fs.String("warmpool", "gvisor-tiny", "SandboxWarmPool the claims reference")
	conc := fs.Int("concurrency", 100, "parallel create calls")
	timeout := fs.Duration("timeout", 30*time.Minute, "give up waiting for Ready after this")
	nodeSel := fs.String("node-selector", "", "extra nodeSelector for Sandboxes, k=v[,k=v]")
	_ = fs.Parse(args)
	if *run == "" {
		return errors.New("-run is required")
	}
	cfg, err := restConfig()
	if err != nil {
		return err
	}
	dyn := dynamic.NewForConfigOrDie(cfg)
	kc := kubernetes.NewForConfigOrDie(cfg)

	gvr := sandboxGVR
	var build func(name string) *unstructured.Unstructured
	switch *kind {
	case "sandbox":
		podTemplate, err := sandboxPodTemplate(ctx, dyn, kc, *ns, *tmpl, *run, *nodeSel)
		if err != nil {
			return err
		}
		build = func(name string) *unstructured.Unstructured {
			return &unstructured.Unstructured{Object: map[string]any{
				"apiVersion": "agents.x-k8s.io/v1beta1",
				"kind":       "Sandbox",
				"metadata":   map[string]any{"name": name, "namespace": *ns, "labels": map[string]any{runLabel: *run}},
				"spec":       map[string]any{"podTemplate": podTemplate},
			}}
		}
	case "claim":
		gvr = claimGVR
		build = func(name string) *unstructured.Unstructured {
			return &unstructured.Unstructured{Object: map[string]any{
				"apiVersion": "extensions.agents.x-k8s.io/v1beta1",
				"kind":       "SandboxClaim",
				"metadata":   map[string]any{"name": name, "namespace": *ns, "labels": map[string]any{runLabel: *run}},
				"spec": map[string]any{
					"warmPoolRef":           map[string]any{"name": *pool},
					"additionalPodMetadata": map[string]any{"labels": map[string]any{runLabel: *run}},
				},
			}}
		}
	default:
		return fmt.Errorf("unknown -kind %q", *kind)
	}

	t := &tracker{byObj: map[string]*objRecord{}}
	names := make([]string, *n)
	for i := range names {
		names[i] = fmt.Sprintf("%s-%d", *run, i)
		t.byObj[names[i]] = &objRecord{Name: names[i]}
	}

	// Informers start before the first create so that no Ready transition is
	// missed. Pods of a claim run are watched without a label selector because
	// warm-pool Pods get the run label only on adoption.
	sel := runLabel + "=" + *run
	dinf := dynamicinformer.NewFilteredDynamicSharedInformerFactory(dyn, 0, *ns, func(o *metav1.ListOptions) { o.LabelSelector = sel })
	inf := dinf.ForResource(gvr).Informer()
	_, _ = inf.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: t.onObject, UpdateFunc: func(_, o any) { t.onObject(o) },
	})
	podSel := sel
	if *kind == "claim" {
		podSel = "agents.x-k8s.io/sandbox-name-hash"
	}
	kinf := informers.NewSharedInformerFactoryWithOptions(kc, 0, informers.WithNamespace(*ns),
		informers.WithTweakListOptions(func(o *metav1.ListOptions) { o.LabelSelector = podSel }))
	_, _ = kinf.Core().V1().Pods().Informer().AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: t.onPod, UpdateFunc: func(_, o any) { t.onPod(o) },
	})
	dinf.Start(ctx.Done())
	kinf.Start(ctx.Done())
	dinf.WaitForCacheSync(ctx.Done())
	kinf.WaitForCacheSync(ctx.Done())

	logf("creating %d %ss, concurrency %d", *n, *kind, *conc)
	t.t0 = time.Now()
	start := time.Now().UTC()
	work := make(chan string)
	var wg sync.WaitGroup
	var createErrs atomic.Int64
	for w := 0; w < *conc; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for name := range work {
				t.mu.Lock()
				r := t.byObj[name]
				r.CreateStart = t.since()
				t.mu.Unlock()
				_, err := dyn.Resource(gvr).Namespace(*ns).Create(ctx, build(name), metav1.CreateOptions{})
				t.mu.Lock()
				r.CreateEnd = t.since()
				if err != nil {
					r.CreateErr = err.Error()
					createErrs.Add(1)
				}
				t.mu.Unlock()
			}
		}()
	}
	for _, name := range names {
		work <- name
	}
	close(work)
	wg.Wait()
	createDone := t.since()
	logf("create calls done in %.1fs, %d errors", createDone/1000, createErrs.Load())

	deadline := time.After(*timeout)
	tick := time.NewTicker(5 * time.Second)
	defer tick.Stop()
	want := int64(*n) - createErrs.Load()
wait:
	for t.ready.Load() < want {
		select {
		case <-ctx.Done():
			break wait
		case <-deadline:
			logf("timeout: %d of %d Ready", t.ready.Load(), want)
			break wait
		case <-tick.C:
			t.mu.Lock()
			var sched, podReady int
			for _, r := range t.byObj {
				if r.PodScheduled > 0 {
					sched++
				}
				if r.PodReady > 0 {
					podReady++
				}
			}
			t.mu.Unlock()
			logf("t=%.0fs ready=%d/%d podsScheduled=%d podsReady=%d", t.since()/1000, t.ready.Load(), want, sched, podReady)
		}
	}

	t.mu.Lock()
	defer t.mu.Unlock()
	var lat, toSched, schedToPodReady, podReadyToReady []float64
	var lastReady float64
	nodes := map[string]int{}
	for _, name := range names {
		r := t.byObj[name]
		emit("OBJECT", r)
		if r.Ready > 0 {
			lat = append(lat, r.LatencyMs)
			lastReady = max(lastReady, r.Ready)
		}
		if r.PodScheduled > 0 {
			toSched = append(toSched, r.PodScheduled-r.CreateStart)
			nodes[r.Node]++
			if r.PodReady > 0 {
				schedToPodReady = append(schedToPodReady, r.PodReady-r.PodScheduled)
			}
		}
		if r.PodReady > 0 && r.Ready > 0 {
			podReadyToReady = append(podReadyToReady, r.Ready-r.PodReady)
		}
	}
	emit("SUMMARY", map[string]any{
		"kind": *kind, "n": *n, "run": *run, "start": start.Format(time.RFC3339Nano),
		"createErrors": createErrs.Load(), "ready": len(lat), "notReady": int(want) - len(lat),
		"createCallsDoneMs": createDone, "createRatePerS": float64(*n) / (createDone / 1000),
		"allReadyMs": lastReady, "createToReadyMs": stats(lat),
		"createToPodScheduledMs": stats(toSched), "podScheduledToPodReadyMs": stats(schedToPodReady),
		"podReadyToReadyMs": stats(podReadyToReady), "podsPerNode": nodes,
	})
	return nil
}

// sandboxPodTemplate returns the SandboxTemplate's pod template with the run
// label added, plus the template-ref-hash label that the controller's
// per-template NetworkPolicy selects on, so directly created Sandboxes get the
// same ingress rules as claimed ones.
func sandboxPodTemplate(ctx context.Context, dyn dynamic.Interface, kc kubernetes.Interface, ns, tmpl, run, nodeSel string) (map[string]any, error) {
	st, err := dyn.Resource(templateGVR).Namespace(ns).Get(ctx, tmpl, metav1.GetOptions{})
	if err != nil {
		return nil, fmt.Errorf("get SandboxTemplate %s: %w", tmpl, err)
	}
	pt, found, err := unstructured.NestedMap(st.Object, "spec", "podTemplate")
	if err != nil || !found {
		return nil, fmt.Errorf("SandboxTemplate %s has no podTemplate", tmpl)
	}
	labels, _, _ := unstructured.NestedStringMap(pt, "metadata", "labels")
	if labels == nil {
		labels = map[string]string{}
	}
	labels[runLabel] = run
	np, err := kc.NetworkingV1().NetworkPolicies(ns).Get(ctx, tmpl+"-network-policy", metav1.GetOptions{})
	if err == nil {
		for k, v := range np.Spec.PodSelector.MatchLabels {
			labels[k] = v
		}
	} else {
		logf("no NetworkPolicy for template %s (%v); Sandboxes get none", tmpl, err)
	}
	lm := map[string]any{}
	for k, v := range labels {
		lm[k] = v
	}
	if err := unstructured.SetNestedMap(pt, lm, "metadata", "labels"); err != nil {
		return nil, err
	}
	if nodeSel != "" {
		sel, _, _ := unstructured.NestedMap(pt, "spec", "nodeSelector")
		if sel == nil {
			sel = map[string]any{}
		}
		for _, kv := range strings.Split(nodeSel, ",") {
			k, v, ok := strings.Cut(kv, "=")
			if !ok {
				return nil, fmt.Errorf("bad -node-selector entry %q", kv)
			}
			sel[k] = v
		}
		if err := unstructured.SetNestedMap(pt, sel, "spec", "nodeSelector"); err != nil {
			return nil, err
		}
	}
	return pt, nil
}

// ---------------------------------------------------------------- exec

type sample struct {
	At   float64 `json:"t"` // seconds after the exec phase started
	Op   string  `json:"op"`
	Ms   float64 `json:"ms"`
	Err  string  `json:"err,omitempty"`
	Init float64 `json:"initMs,omitempty"`
	Conn int     `json:"conn"`
}

type collector struct {
	mu      sync.Mutex
	t0      time.Time
	samples []sample
}

func (c *collector) add(s sample) {
	c.mu.Lock()
	c.samples = append(c.samples, s)
	c.mu.Unlock()
}

type routerClient struct {
	addr, ns  string
	grpcPort  int
	restPort  int
	token     atomic.Value
	conns     []*grpc.ClientConn
	procs     []processv1.ProcessServiceClient
	httpConns []*http.Client
}

func (rc *routerClient) md(sandbox string, port int) metadata.MD {
	return metadata.Pairs("x-sandbox-id", sandbox, "x-sandbox-namespace", rc.ns,
		"x-sandbox-port", fmt.Sprint(port), "authorization", "Bearer "+rc.token.Load().(string))
}

func (rc *routerClient) httpReq(ctx context.Context, conn int, method, sandbox, path string, body io.Reader) error {
	req, err := http.NewRequestWithContext(ctx, method, "https://"+rc.addr+path, body)
	if err != nil {
		return err
	}
	req.Header.Set("X-Sandbox-ID", sandbox)
	req.Header.Set("X-Sandbox-Namespace", rc.ns)
	req.Header.Set("X-Sandbox-Port", fmt.Sprint(rc.restPort))
	req.Header.Set("Authorization", "Bearer "+rc.token.Load().(string))
	resp, err := rc.httpConns[conn].Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	if resp.StatusCode/100 != 2 {
		return fmt.Errorf("http %d", resp.StatusCode)
	}
	return nil
}

// execOnce runs the command through ProcessService.Start and returns the time
// to the InitEvent (the process started) and to the ExitEvent.
func (rc *routerClient) execOnce(ctx context.Context, conn int, sandbox string, cmd []string) (initMs, totalMs float64, err error) {
	start := time.Now()
	ctx = metadata.NewOutgoingContext(ctx, rc.md(sandbox, rc.grpcPort))
	stream, err := rc.procs[conn].Start(ctx, &processv1.StartRequest{Config: &processv1.ProcessConfig{Command: cmd}})
	if err != nil {
		return 0, 0, err
	}
	exited := false
	for {
		ev, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return initMs, 0, err
		}
		if ev.GetInit() != nil {
			initMs = float64(time.Since(start).Microseconds()) / 1000
		}
		if x := ev.GetExit(); x != nil {
			exited = true
			if x.GetExitCode() != 0 {
				return initMs, 0, fmt.Errorf("exit code %d", x.GetExitCode())
			}
		}
	}
	if !exited {
		return initMs, 0, errors.New("stream ended without ExitEvent")
	}
	return initMs, float64(time.Since(start).Microseconds()) / 1000, nil
}

func errClass(err error) string {
	if err == nil {
		return ""
	}
	if s, ok := status.FromError(err); ok && s.Code() != 0 {
		return "grpc:" + s.Code().String()
	}
	msg := err.Error()
	if len(msg) > 80 {
		msg = msg[:80]
	}
	return msg
}

func runExec(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("exec", flag.ExitOnError)
	ns := fs.String("namespace", "sandbox-poc", "sandbox namespace")
	run := fs.String("run", "", "drive the Ready Sandboxes with this run label")
	limit := fs.Int("limit", 0, "drive at most this many sandboxes (0: all)")
	addr := fs.String("router", "sandbox-router-svc.agent-sandbox-system.svc:8443", "router TLS address")
	serverName := fs.String("server-name", "sandbox-router-svc.agent-sandbox-system.svc", "TLS server name")
	caFile := fs.String("ca", "/etc/loadgen/ca/ca.crt", "router CA bundle")
	tokenFile := fs.String("token-file", "/var/run/secrets/kubernetes.io/serviceaccount/token", "bearer token for the router's TokenReview")
	nconns := fs.Int("conns", 32, "TLS connections to the router, each for both gRPC and REST; sandboxes share them round-robin")
	duration := fs.Duration("duration", 5*time.Minute, "how long to drive the load, after the ramp")
	ramp := fs.Duration("ramp", 7*time.Second, "spread the sandboxes' first rounds over this")
	warmup := fs.Duration("warmup", 30*time.Second, "leave this much of the start out of the summary")
	thinkMin := fs.Duration("think-min", 3*time.Second, "minimum think time")
	thinkMax := fs.Duration("think-max", 7*time.Second, "maximum think time")
	readEvery := fs.Int("read-every", 5, "read the file every Nth round")
	cmdStr := fs.String("cmd", "echo; sleep 1", "shell command each round runs")
	samplesOut := fs.Bool("samples", true, "print every sample as a SAMPLE line")
	_ = fs.Parse(args)
	if *run == "" {
		return errors.New("-run is required")
	}
	cfg, err := restConfig()
	if err != nil {
		return err
	}
	dyn := dynamic.NewForConfigOrDie(cfg)
	list, err := dyn.Resource(sandboxGVR).Namespace(*ns).List(ctx, metav1.ListOptions{LabelSelector: runLabel + "=" + *run})
	if err != nil {
		return err
	}
	var sandboxes []string
	for _, u := range list.Items {
		conds, _, _ := unstructured.NestedSlice(u.Object, "status", "conditions")
		if conditionTrue(conds, "Ready") {
			sandboxes = append(sandboxes, u.GetName())
		}
	}
	sort.Strings(sandboxes)
	if *limit > 0 && len(sandboxes) > *limit {
		sandboxes = sandboxes[:*limit]
	}
	if len(sandboxes) == 0 {
		return fmt.Errorf("no Ready sandboxes with %s=%s", runLabel, *run)
	}

	ca, err := os.ReadFile(*caFile)
	if err != nil {
		return err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return errors.New("CA bundle holds no certificate")
	}
	tlsCfg := &tls.Config{MinVersion: tls.VersionTLS12, ServerName: *serverName, RootCAs: pool}
	rc := &routerClient{addr: *addr, ns: *ns, grpcPort: 9090, restPort: 8080}
	readToken := func() error {
		b, err := os.ReadFile(*tokenFile)
		if err != nil {
			return err
		}
		rc.token.Store(strings.TrimSpace(string(b)))
		return nil
	}
	if err := readToken(); err != nil {
		return err
	}
	go func() {
		for range time.Tick(time.Minute) {
			_ = readToken()
		}
	}()
	// Separate ClientConns and Transports give separate TCP connections, which
	// the Service spreads over the router replicas.
	for i := 0; i < *nconns; i++ {
		cc, err := grpc.NewClient(*addr, grpc.WithTransportCredentials(credentials.NewTLS(tlsCfg)), grpc.WithDisableRetry())
		if err != nil {
			return err
		}
		rc.conns = append(rc.conns, cc)
		rc.procs = append(rc.procs, processv1.NewProcessServiceClient(cc))
		rc.httpConns = append(rc.httpConns, &http.Client{Timeout: 60 * time.Second, Transport: &http.Transport{
			TLSClientConfig: tlsCfg.Clone(), ForceAttemptHTTP2: true, MaxIdleConnsPerHost: 4,
		}})
	}

	// Setup: write the file each fifth round reads.
	logf("setup: writing the read file into %d sandboxes", len(sandboxes))
	payload := strings.Repeat("agent-sandbox scale test\n", 40) // 1000 bytes
	var setupErrs atomic.Int64
	{
		sem := make(chan struct{}, 50)
		var wg sync.WaitGroup
		for i, sb := range sandboxes {
			wg.Add(1)
			sem <- struct{}{}
			go func() {
				defer wg.Done()
				defer func() { <-sem }()
				var err error
				for attempt := 0; attempt < 5; attempt++ {
					cctx, cancel := context.WithTimeout(ctx, 30*time.Second)
					err = rc.httpReq(cctx, i%*nconns, http.MethodPut, sb, "/v1/files/loadgen/data.txt", strings.NewReader(payload))
					cancel()
					if err == nil {
						return
					}
					time.Sleep(time.Second)
				}
				setupErrs.Add(1)
				logf("setup %s: %v", sb, err)
			}()
		}
		wg.Wait()
	}
	logf("setup done, %d errors; driving %d sandboxes for %s", setupErrs.Load(), len(sandboxes), *duration)

	col := &collector{t0: time.Now()}
	runCtx, cancel := context.WithTimeout(ctx, *ramp+*duration)
	defer cancel()
	cmd := []string{"/bin/sh", "-c", *cmdStr}
	var wg sync.WaitGroup
	for i, sb := range sandboxes {
		wg.Add(1)
		conn := i % *nconns
		go func() {
			defer wg.Done()
			r := rand.New(rand.NewPCG(uint64(i), 42))
			select {
			case <-runCtx.Done():
				return
			case <-time.After(time.Duration(r.Int64N(int64(*ramp) + 1))):
			}
			for round := 1; runCtx.Err() == nil; round++ {
				at := time.Since(col.t0).Seconds()
				cctx, ccancel := context.WithTimeout(runCtx, 60*time.Second)
				initMs, totalMs, err := rc.execOnce(cctx, conn, sb, cmd)
				ccancel()
				if runCtx.Err() != nil {
					return // a call cut short by the end of the run is not a result
				}
				col.add(sample{At: at, Op: "exec", Ms: totalMs, Init: initMs, Err: errClass(err), Conn: conn})
				if round%*readEvery == 0 {
					at := time.Since(col.t0).Seconds()
					t := time.Now()
					cctx, ccancel := context.WithTimeout(runCtx, 60*time.Second)
					err := rc.httpReq(cctx, conn, http.MethodGet, sb, "/v1/files/loadgen/data.txt", nil)
					ccancel()
					if runCtx.Err() != nil {
						return
					}
					col.add(sample{At: at, Op: "read", Ms: float64(time.Since(t).Microseconds()) / 1000, Err: errClass(err), Conn: conn})
				}
				think := *thinkMin + time.Duration(r.Int64N(int64(*thinkMax-*thinkMin)+1))
				select {
				case <-runCtx.Done():
					return
				case <-time.After(think):
				}
			}
		}()
	}

	// Progress every 10 s, from the samples of that interval.
	go func() {
		tick := time.NewTicker(10 * time.Second)
		defer tick.Stop()
		seen := 0
		for {
			select {
			case <-runCtx.Done():
				return
			case <-tick.C:
			}
			col.mu.Lock()
			cur := append([]sample(nil), col.samples[seen:]...)
			seen = len(col.samples)
			col.mu.Unlock()
			var initMs, execMs []float64
			errs := 0
			for _, s := range cur {
				if s.Err != "" {
					errs++
					continue
				}
				if s.Op == "exec" {
					initMs = append(initMs, s.Init)
					execMs = append(execMs, s.Ms)
				}
			}
			si, se := stats(initMs), stats(execMs)
			logf("t=%.0fs req/s=%.1f errors=%d start p50/p99=%.0f/%.0fms exec p50/p99=%.0f/%.0fms",
				time.Since(col.t0).Seconds(), float64(len(cur))/10, errs, si["p50"], si["p99"], se["p50"], se["p99"])
		}
	}()

	var ru0 syscall.Rusage
	_ = syscall.Getrusage(syscall.RUSAGE_SELF, &ru0)
	wg.Wait()
	elapsed := time.Since(col.t0).Seconds()
	var ru1 syscall.Rusage
	_ = syscall.Getrusage(syscall.RUSAGE_SELF, &ru1)
	cpuS := tvSec(ru1.Utime) + tvSec(ru1.Stime) - tvSec(ru0.Utime) - tvSec(ru0.Stime)

	from := warmup.Seconds()
	to := elapsed
	var initMs, execMs, readMs, roundMs []float64
	errsBy := map[string]int{}
	var count, errCount int
	perConn := map[int]int{}
	for _, s := range col.samples {
		if *samplesOut {
			emit("SAMPLE", s)
		}
		if s.At < from {
			continue
		}
		count++
		perConn[s.Conn]++
		if s.Err != "" {
			errCount++
			errsBy[s.Op+" "+s.Err]++
			continue
		}
		switch s.Op {
		case "exec":
			initMs = append(initMs, s.Init)
			execMs = append(execMs, s.Ms)
			roundMs = append(roundMs, s.Ms)
		case "read":
			readMs = append(readMs, s.Ms)
		}
	}
	window := to - from
	emit("SUMMARY", map[string]any{
		"run": *run, "sandboxes": len(sandboxes), "setupErrors": setupErrs.Load(), "conns": *nconns,
		"windowS": window, "requests": count, "requestsPerS": float64(count) / window,
		"roundsPerS": float64(len(execMs)) / window, "errors": errCount, "errorsBy": errsBy,
		"startToInitMs": stats(initMs), "execCallMs": stats(execMs), "readMs": stats(readMs),
		"roundMs": stats(roundMs), "driverCPUSeconds": cpuS, "driverCPUCores": cpuS / elapsed,
	})
	return nil
}

func tvSec(tv syscall.Timeval) float64 { return float64(tv.Sec) + float64(tv.Usec)/1e6 }

func stats(v []float64) map[string]float64 {
	if len(v) == 0 {
		return map[string]float64{"n": 0}
	}
	s := append([]float64(nil), v...)
	sort.Float64s(s)
	q := func(p float64) float64 {
		i := int(p*float64(len(s))+0.5) - 1
		return s[min(max(i, 0), len(s)-1)]
	}
	var sum float64
	for _, x := range s {
		sum += x
	}
	return map[string]float64{"n": float64(len(s)), "p50": q(0.5), "p90": q(0.9), "p99": q(0.99),
		"max": s[len(s)-1], "mean": sum / float64(len(s))}
}
