//go:build !darwin || !cgo

package main

import "os"

// ImageIO is required for device transfers. Portable tests can still use
// the offline JPEG/PNG fixtures without guessing a UTI from the extension.
func imageType(*os.File) string { return "" }
