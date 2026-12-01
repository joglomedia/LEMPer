package main

import (
	"reflect"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

func TestVisibleDirectoryUsesOnlyItsFileGrant(t *testing.T) {
	const primary = `{"version":1,"subject":"alice","role":"hosting","quota":"unavailable","grants":[
		{"id":"dir-media","kind":"directory","name":"Customer media","generation":2,"actions":["files.list"]},
		{"id":"app-a","kind":"app","name":"example.test/blog","generation":2,"actions":["app.read","files.list"]}]}`
	snapshot, err := inventory.Parse([]byte(primary))
	if err != nil {
		t.Fatal(err)
	}
	dashboard := &inventory.Dashboard{Subject: "alice"}
	want := []server.Site{{ID: "dir-media", Name: "Customer media", Directory: true, Generation: 2, List: true}}
	got, _ := visibleSites(snapshot, dashboard)
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("visible resources = %+v, want %+v", got, want)
	}
	dashboard.Subject = "bob"
	if got, _ := visibleSites(snapshot, dashboard); len(got) != 0 {
		t.Fatal("directory crossed subjects")
	}
}
