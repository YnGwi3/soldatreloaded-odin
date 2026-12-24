package queue

// The public gather queue's two waiting surfaces, shared by the client hub (menu), the
// match and the client's window:
//
//   limbo.odin   the popup shown when a queued player is in neither mini-game: wait and
//                minimize to the widget, play the deathmatch, play Super Soldat Mates
//                (and any future mini-game), or stay; and the ACCEPT fallback panel
//   widget.odin  the compact always-on-top, draggable queue bar: a status line with the
//                queued count and players, and OPEN / LEAVE QUEUE below it; its size and
//                opacity come from interface.widget_size and widget_opacity
//
// It reads only the line's gather state through online (online/limbo.odin owns when a
// player is in limbo) and draws with the shared UI's faces and shapes.
