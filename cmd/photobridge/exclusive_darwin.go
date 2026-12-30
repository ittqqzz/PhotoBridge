//go:build darwin && cgo

package main

/*
#include <stdio.h>
#include <stdlib.h>
static int move_exclusive(int fd, const char *from, const char *to) {
    return renameatx_np(fd, from, fd, to, RENAME_EXCL);
}
*/
import "C"
import "unsafe"

func exclusiveRename(fd uintptr, from, to string) error {
	a, b := C.CString(from), C.CString(to)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	if rc, err := C.move_exclusive(C.int(fd), a, b); rc != 0 {
		return err
	}
	return nil
}
