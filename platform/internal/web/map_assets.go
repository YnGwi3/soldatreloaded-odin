package web

import (
	"encoding/json"
	"sync"
)

// MapBounds is a map's world-coordinate extent, matching the static SVG's viewBox.
type MapBounds struct {
	MinX   float64 `json:"min_x"`
	MinY   float64 `json:"min_y"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

var (
	mapBoundsOnce sync.Once
	mapBoundsData map[string]MapBounds
)

func mapBounds() map[string]MapBounds {
	mapBoundsOnce.Do(func() {
		raw, err := staticFiles.ReadFile("static/maps/bounds.json")
		if err != nil {
			return
		}
		_ = json.Unmarshal(raw, &mapBoundsData)
	})
	return mapBoundsData
}
