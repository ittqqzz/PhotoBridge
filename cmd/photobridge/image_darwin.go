//go:build darwin && cgo

package main

/*
#cgo LDFLAGS: -framework ImageIO -framework CoreGraphics -framework CoreFoundation
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <unistd.h>

// ImageIO sees only bytes from the already opened, no-follow descriptor.
// Supplying a filename here can make a misleading suffix influence detection.
static size_t readImage(void *info, void *buffer, off_t pos, size_t count) {
    ssize_t n = pread((int)(intptr_t)info, buffer, count, pos);
    return n > 0 ? n : 0;
}
static void identifyImage(int fd, off_t size, char *result, int length) {
    CGDataProviderDirectCallbacks callbacks = {0, NULL, NULL, readImage, NULL};
    CGDataProviderRef provider = CGDataProviderCreateDirect((void *)(intptr_t)fd, size, &callbacks);
    if (!provider) return;
    CGImageSourceRef src = CGImageSourceCreateWithDataProvider(provider, NULL);
    if (src) {
        CFStringRef uti = CGImageSourceGetType(src);
        if (uti && !CFStringGetCString(uti, result, length, kCFStringEncodingUTF8)) result[0] = 0;
        CFRelease(src);
    }
    CGDataProviderRelease(provider);
}
*/
import "C"

import (
	"os"
	"runtime"
)

func imageType(f *os.File) string {
	info, err := f.Stat()
	if err != nil || info.Size() == 0 {
		return ""
	}
	var buf [256]C.char
	C.identifyImage(C.int(f.Fd()), C.off_t(info.Size()), &buf[0], C.int(len(buf)))
	runtime.KeepAlive(f)
	return C.GoString(&buf[0])
}
