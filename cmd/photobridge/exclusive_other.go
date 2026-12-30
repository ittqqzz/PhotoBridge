//go:build !darwin || !cgo

package main

import "errors"

func exclusiveRename(fd uintptr, from, to string) error {
	return errors.New("exclusive rename unavailable")
}
