package store

import (
	"testing"
	"time"

	"github.com/hoobiboobi/ci-accelerator/internal/history"
)

// A job whose start is past retention stays while a build of it is kept:
// without it the build loses its project (its pages, its comparisons).
// A job with no build left goes at that age.
func TestPruneKeepsTheJobOfAKeptBuild(t *testing.T) {
	c := &clock{time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)}
	s := open(t, t.TempDir(), c)
	var b *history.Build
	for _, f := range fixtures(t, s.SecretKey()) {
		if f.Attribution.State == history.Attributed {
			b = f
			break
		}
	}
	if b == nil {
		t.Fatal("no attributed fixture")
	}
	old := c.t.AddDate(0, 0, -49) // a job started 49 days ago, retention 30
	kept := Job{Instance: b.Attribution.Instance, JobID: b.Attribution.Job, PipelineID: b.Attribution.Pipeline,
		ProjectID: 42, ProjectPath: "example/app", Name: "build", Stage: "build", StartedAt: old}
	gone := kept
	gone.JobID, gone.Name = b.Attribution.Job+1000, "lint"
	for _, j := range []Job{kept, gone} {
		if err := s.SaveJob(ctx, j); err != nil {
			t.Fatal(err)
		}
	}
	b.Completed = c.t // the build ended now: it is kept
	if _, err := s.SaveBuild(ctx, Build{Build: b, Generation: 1}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Prune(ctx); err != nil {
		t.Fatal(err)
	}
	has := func(id uint64) bool {
		var n int
		if err := s.db.QueryRow("SELECT count(*) FROM jobs WHERE job_id = ?", id).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n == 1
	}
	if !has(kept.JobID) {
		t.Error("the job of a kept build was deleted")
	}
	if has(gone.JobID) {
		t.Error("a job past retention with no build was kept")
	}
	var project uint64
	if err := s.db.QueryRow("SELECT COALESCE(j.project_id, 0) FROM builds bl LEFT JOIN jobs j ON j.instance = bl.instance AND j.job_id = bl.job_id LIMIT 1").Scan(&project); err != nil {
		t.Fatal(err)
	}
	if project != 42 {
		t.Errorf("the kept build's job names project %d, want 42", project)
	}
}
