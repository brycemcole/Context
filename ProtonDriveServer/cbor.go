package main

import (
	"encoding/binary"
	"errors"
)

var errCBOR = errors.New("malformed CBOR")

// decodeCBOR reads one value of the small CBOR subset App Attest uses:
// unsigned and negative integers, byte and text strings, arrays, and maps
// with text keys. Maps become map[string]any and byte strings []byte.
func decodeCBOR(data []byte) (value any, rest []byte, err error) {
	return cborValue(data, 0)
}

func cborValue(data []byte, depth int) (any, []byte, error) {
	if len(data) == 0 || depth > 8 {
		return nil, nil, errCBOR
	}
	major, info := data[0]>>5, data[0]&31
	data = data[1:]
	n := uint64(info)
	if info >= 24 {
		size := 1 << (info - 24)
		if info > 27 || len(data) < size {
			return nil, nil, errCBOR
		}
		var wide [8]byte
		copy(wide[8-size:], data[:size])
		n, data = binary.BigEndian.Uint64(wide[:]), data[size:]
	}
	switch major {
	case 0:
		return n, data, nil
	case 1:
		if n > 1<<62 {
			return nil, nil, errCBOR
		}
		return -1 - int64(n), data, nil
	case 2, 3:
		if n > uint64(len(data)) {
			return nil, nil, errCBOR
		}
		if major == 3 {
			return string(data[:n]), data[n:], nil
		}
		return data[:n:n], data[n:], nil
	case 4:
		if n > uint64(len(data)) { // every element takes at least one byte
			return nil, nil, errCBOR
		}
		list := []any{}
		for range n {
			var v any
			var err error
			if v, data, err = cborValue(data, depth+1); err != nil {
				return nil, nil, err
			}
			list = append(list, v)
		}
		return list, data, nil
	case 5:
		if n > uint64(len(data)) {
			return nil, nil, errCBOR
		}
		m := map[string]any{}
		for range n {
			k, rest, err := cborValue(data, depth+1)
			if err != nil {
				return nil, nil, err
			}
			key, ok := k.(string)
			if _, repeated := m[key]; !ok || repeated {
				return nil, nil, errCBOR
			}
			if m[key], data, err = cborValue(rest, depth+1); err != nil {
				return nil, nil, err
			}
		}
		return m, data, nil
	}
	return nil, nil, errCBOR
}
