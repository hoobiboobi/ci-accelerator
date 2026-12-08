package gitlab

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"

	"github.com/hoobiboobi/ci-accelerator/internal/history"
)

// issued is a person's token of one GitLab, as auth.Viewer is.
type issued struct {
	tok Token
	by  string
}

func (i issued) Token(ctx context.Context) (string, error)           { return i.tok.Token(ctx) }
func (i issued) Renew(ctx context.Context, r string) (string, error) { return i.tok.Renew(ctx, r) }
func (i issued) Who() string                                         { return "alice" }

func (i issued) IssuedBy() string { return i.by }

// With several GitLabs, a token one of them issued is never sent to
// another: every read for the other answers ErrOtherGitLab (or no) before
// any request, and the issuer is still read with it.
func TestTokenGoesOnlyToItsOwnGitLab(t *testing.T) {
	var mu sync.Mutex
	hits := map[string]int{}
	srv := func(name string) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			mu.Lock()
			hits[name]++
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"id":1,"username":"alice"}`))
		}))
	}
	a, b := srv("a"), srv("b")
	defer a.Close()
	defer b.Close()
	c := New([]string{a.URL, b.URL})
	instA, instB := history.InstancePrefix(a.URL), history.InstancePrefix(b.URL)
	cred := issued{tok: "at-alice-A", by: instA}
	ctx := context.Background()

	if c.Sends(cred, instB) || !c.Sends(cred, instA) || !c.Sends(Token("x"), instB) {
		t.Fatalf("Sends: B %v, A %v, installation token at B %v", c.Sends(cred, instB), c.Sends(cred, instA), c.Sends(Token("x"), instB))
	}
	if _, err := c.Pipeline(ctx, cred, instB, 42, 100); !errors.Is(err, ErrOtherGitLab) {
		t.Errorf("Pipeline at B: %v", err)
	}
	if _, err := c.JobLogPart(ctx, cred, instB, 42, 1001, LogQuery{}); !errors.Is(err, ErrOtherGitLab) {
		t.Errorf("JobLogPart at B: %v", err)
	}
	if _, _, err := c.Changed(ctx, cred, instB, 42, "a", "b"); !errors.Is(err, ErrOtherGitLab) {
		t.Errorf("Changed at B: %v", err)
	}
	if _, err := c.User(ctx, cred, instB); !errors.Is(err, ErrOtherGitLab) {
		t.Errorf("User at B: %v", err)
	}
	if ok, _ := c.CanReadJobs(ctx, cred, instB, 42); ok {
		t.Error("CanReadJobs at B: yes")
	}
	if _, err := c.User(ctx, cred, instA); err != nil {
		t.Errorf("User at A: %v", err)
	}
	mu.Lock()
	defer mu.Unlock()
	if hits["b"] != 0 || hits["a"] != 1 {
		t.Errorf("requests: A %d (want 1), B %d (want 0)", hits["a"], hits["b"])
	}
}
