package main

import (
	"crypto/x509"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"sync"
)

// Android 14 moved active system roots into the updatable Conscrypt APEX.
// Go's Unix root list still points at the older system partition. Select the
// current store as a whole so removed roots do not reappear through a union.
// Other platforms use the platform verification already supplied by crypto/x509.
var platformRoots = sync.OnceValue(func() *x509.CertPool {
	if runtime.GOOS != "android" {
		return nil
	}
	user := strconv.Itoa(os.Getuid() / 100000)
	return readAndroidRoots("/apex/com.android.conscrypt/cacerts",
		"/system/etc/security/cacerts", filepath.Join("/data/misc/user", user, "cacerts-removed"))
})

func readAndroidRoots(apex, system, removed string) *x509.CertPool {
	dir := apex
	files, _ := os.ReadDir(dir)
	if len(files) == 0 {
		dir = system
		files, _ = os.ReadDir(dir)
	}
	pool := x509.NewCertPool()
	for _, file := range files {
		if file.IsDir() {
			continue
		}
		if _, err := os.Stat(filepath.Join(removed, file.Name())); err == nil {
			continue
		}
		if data, err := os.ReadFile(filepath.Join(dir, file.Name())); err == nil {
			if !pool.AppendCertsFromPEM(data) {
				if cert, err := x509.ParseCertificate(data); err == nil {
					pool.AddCert(cert)
				}
			}
		}
	}
	return pool
}
