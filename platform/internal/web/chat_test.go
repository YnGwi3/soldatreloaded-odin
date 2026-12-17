package web

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"soldatreloaded/platform/internal/store"
)

type chatMessageView struct {
	ID        int64  `json:"id"`
	Channel   string `json:"channel"`
	Faction   string `json:"faction"`
	ClanID    int64  `json:"clan_id"`
	SenderID  int64  `json:"sender_id"`
	Sender    string `json:"sender"`
	TargetID  int64  `json:"target_id"`
	Target    string `json:"target"`
	Text      string `json:"text"`
	CreatedAt int64  `json:"created_at"`
}

type chatView struct {
	Messages []chatMessageView `json:"messages"`
	LatestID int64             `json:"latest_id"`
}

func chatPayload(t *testing.T, channel, text, to string) string {
	t.Helper()
	payload := map[string]string{"channel": channel, "text": text}
	if to != "" {
		payload["to"] = to
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

func chatPost(t *testing.T, client *http.Client, base, bearer, csrf, payload string) (*http.Response, string) {
	t.Helper()
	req, err := http.NewRequest("POST", base+"/api/social/chat", strings.NewReader(payload))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	if csrf != "" {
		req.Header.Set("X-CSRF-Token", csrf)
	}
	hc := client
	if hc == nil {
		hc = http.DefaultClient
	}
	resp, err := hc.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body(t, resp)
}

func chatGet(t *testing.T, client *http.Client, base, bearer, query string) (*http.Response, string) {
	t.Helper()
	target := base + "/api/social/chat"
	if query != "" {
		target += "?" + query
	}
	req, err := http.NewRequest("GET", target, nil)
	if err != nil {
		t.Fatal(err)
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	hc := client
	if hc == nil {
		hc = http.DefaultClient
	}
	resp, err := hc.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body(t, resp)
}

func decodeChat(t *testing.T, text string) chatView {
	t.Helper()
	var out chatView
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("chat JSON: %v: %s", err, text)
	}
	return out
}

func expectChatMessage(t *testing.T, resp *http.Response, text string, wantStatus int) chatMessageView {
	t.Helper()
	if resp.StatusCode != wantStatus {
		t.Fatalf("chat POST: status %d, want %d: %s", resp.StatusCode, wantStatus, text)
	}
	var out struct {
		Message chatMessageView `json:"message"`
	}
	if err := json.Unmarshal([]byte(text), &out); err != nil {
		t.Fatalf("chat POST JSON: %v: %s", err, text)
	}
	return out.Message
}

func equalChatIDs(t *testing.T, where string, got, want []int64) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("%s sees ids %v, want %v", where, got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("%s sees ids %v, want %v", where, got, want)
		}
	}
}

func TestSocialChatAPIVisibilityCSRFAndValidation(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	ctx := context.Background()
	now := time.Now().Unix()

	aliceClient, aliceAuth := webRegister(t, ts, "Alice")
	aliceID := aliceAuth.Account.ID
	bob := registerAccount(t, ts, "Bob", "correct horse battery")
	carol := registerAccount(t, ts, "Carol", "correct horse battery")
	dave := registerAccount(t, ts, "Dave", "correct horse battery")
	eve := registerAccount(t, ts, "Eve", "correct horse battery")
	bobID, carolID, eveID := bob.Account.ID, carol.Account.ID, eve.Account.ID
	for _, p := range []struct {
		id      int64
		faction string
	}{
		{aliceID, store.FactionCommunists},
		{bobID, store.FactionCommunists},
		{carolID, store.FactionFascists},
		{eveID, store.FactionCommunists},
	} {
		if err := st.SaveProfile(ctx, p.id, p.faction, "", "", now); err != nil {
			t.Fatal(err)
		}
	}
	red, err := st.CreateClan(ctx, aliceID, "Red Star", "RS", now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinClan(ctx, bobID, "RS", now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateClan(ctx, carolID, "Axis", "AX", now); err != nil {
		t.Fatal(err)
	}
	// Alice is friends with Bob and Carol; Eve is friends with nobody.
	friend := func(a, b int64) {
		t.Helper()
		if out, err := st.SendFriendRequest(ctx, a, b, now); err != nil || out != store.FriendRequestSent {
			t.Fatalf("friend request: %v %v", out, err)
		}
		if err := st.AcceptFriendRequest(ctx, b, a, now); err != nil {
			t.Fatal(err)
		}
	}
	friend(aliceID, bobID)
	friend(aliceID, carolID)

	// --- Authentication ---
	resp, text := chatGet(t, ts.Client(), base, "", "")
	if resp.StatusCode != http.StatusUnauthorized || !strings.Contains(text, `"error":"sign in first"`) {
		t.Fatalf("guest GET chat: %d %s", resp.StatusCode, text)
	}
	resp, text = chatPost(t, ts.Client(), base, "", "", chatPayload(t, "faction", "hi", ""))
	if resp.StatusCode != http.StatusUnauthorized || !strings.Contains(text, `"error"`) {
		t.Fatalf("guest POST chat: %d %s", resp.StatusCode, text)
	}

	// --- Cookie auth requires CSRF on POST only; Bearer needs none ---
	csrf := csrfFor(t, aliceClient, base)
	resp, text = chatGet(t, aliceClient, base, "", "")
	if resp.StatusCode != http.StatusOK || !strings.Contains(text, `"messages":[]`) || !strings.Contains(text, `"latest_id":0`) {
		t.Fatalf("empty cookie GET chat: %d %s", resp.StatusCode, text)
	}
	resp, text = chatPost(t, aliceClient, base, "", "", chatPayload(t, "faction", "no csrf", ""))
	if resp.StatusCode != http.StatusForbidden || !strings.Contains(text, `"error"`) {
		t.Fatalf("cookie POST without CSRF: %d %s", resp.StatusCode, text)
	}
	resp, text = chatPost(t, aliceClient, base, "", "not-the-token", chatPayload(t, "faction", "bad csrf", ""))
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("cookie POST with a wrong CSRF token: %d %s", resp.StatusCode, text)
	}
	resp, text = chatPost(t, aliceClient, base, "", csrf, chatPayload(t, "faction", "  cookie hello  ", ""))
	m1 := expectChatMessage(t, resp, text, http.StatusCreated)
	if m1.ID == 0 || m1.Channel != "faction" || m1.Faction != "communists" || m1.ClanID != 0 ||
		m1.SenderID != aliceID || m1.Sender != "Alice" || m1.TargetID != 0 || m1.Target != "" ||
		m1.Text != "cookie hello" || m1.CreatedAt <= 0 {
		t.Fatalf("cookie-auth message: %+v", m1)
	}

	bearerPost := func(token, channel, msgText, to string) chatMessageView {
		t.Helper()
		resp, bodyText := chatPost(t, nil, base, token, "", chatPayload(t, channel, msgText, to))
		return expectChatMessage(t, resp, bodyText, http.StatusCreated)
	}
	m2 := bearerPost(carol.Token, "faction", "fascist hello", "")
	m3 := bearerPost(aliceAuth.Token, "clan", "clan hello", "")
	if m3.Channel != "clan" || m3.Faction != "" || m3.ClanID != red.ID || m3.SenderID != aliceID ||
		m3.Sender != "Alice" || m3.TargetID != 0 || m3.Target != "" {
		t.Fatalf("clan message: %+v", m3)
	}
	m4 := bearerPost(bob.Token, "clan", "bob clan", "")
	m5 := bearerPost(carol.Token, "clan", "axis hello", "")
	m6 := bearerPost(aliceAuth.Token, "dm", "hi bob", "bob")
	if m6.Channel != "dm" || m6.Faction != "" || m6.ClanID != 0 || m6.SenderID != aliceID ||
		m6.Sender != "Alice" || m6.TargetID != bobID || m6.Target != "Bob" || m6.Text != "hi bob" {
		t.Fatalf("dm message: %+v", m6)
	}
	m7 := bearerPost(bob.Token, "dm", "hi alice", "Alice")
	m8 := bearerPost(aliceAuth.Token, "dm", "hi carol", "Carol")
	m9 := bearerPost(carol.Token, "dm", "hi alice from carol", "alice")
	if m9.SenderID != carolID || m9.Sender != "Carol" || m9.TargetID != aliceID || m9.Target != "Alice" {
		t.Fatalf("received dm message: %+v", m9)
	}

	// The stored row shape is the contract with the gather server.
	var (
		rowChannel, rowFaction string
		rowClan, rowTarget     sql.NullInt64
	)
	readRow := func(id int64) {
		t.Helper()
		if err := st.DB().QueryRowContext(ctx, `
			SELECT channel, faction, clan_id, target_account_id FROM social_messages WHERE id = ?`, id).Scan(
			&rowChannel, &rowFaction, &rowClan, &rowTarget); err != nil {
			t.Fatal(err)
		}
	}
	readRow(m6.ID)
	if rowChannel != "dm" || rowFaction != "" || rowClan.Valid || !rowTarget.Valid || rowTarget.Int64 != bobID {
		t.Fatalf("stored dm row: %q %q clan=%+v target=%+v", rowChannel, rowFaction, rowClan, rowTarget)
	}
	readRow(m3.ID)
	if rowChannel != "clan" || rowFaction != "" || !rowClan.Valid || rowClan.Int64 != red.ID || rowTarget.Valid {
		t.Fatalf("stored clan row: %q %q clan=%+v target=%+v", rowChannel, rowFaction, rowClan, rowTarget)
	}

	// --- Validation: bad channel, prerequisites, text and DM rules are 400 JSON errors ---
	expectStatus := func(resp *http.Response, text string, want int, wantSubstr string) {
		t.Helper()
		if resp.StatusCode != want || !strings.Contains(text, wantSubstr) {
			t.Fatalf("chat: got %d %s, want %d containing %q", resp.StatusCode, text, want, wantSubstr)
		}
	}
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", `{"channel":"global","text":"hi"}`)
	expectStatus(resp, text, http.StatusBadRequest, `"error"`)
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", `{"channel":"","text":"hi"}`)
	expectStatus(resp, text, http.StatusBadRequest, `"error"`)
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", `{not json`)
	expectStatus(resp, text, http.StatusBadRequest, `"error"`)
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", `{"channel":"faction","text":"hi"} {"x":1}`)
	expectStatus(resp, text, http.StatusBadRequest, "send one JSON object")
	// Prerequisites: Dave has no faction and no clan; Eve is not Alice's friend.
	resp, text = chatPost(t, nil, base, dave.Token, "", chatPayload(t, "faction", "hi", ""))
	expectStatus(resp, text, http.StatusBadRequest, "Choose a faction before using faction chat.")
	resp, text = chatPost(t, nil, base, dave.Token, "", chatPayload(t, "clan", "hi", ""))
	expectStatus(resp, text, http.StatusBadRequest, "Join a clan before using clan chat.")
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", chatPayload(t, "dm", "hi", "Eve"))
	expectStatus(resp, text, http.StatusBadRequest, "You can only send a direct message to a friend.")
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", chatPayload(t, "dm", "hi", "alice"))
	expectStatus(resp, text, http.StatusBadRequest, "You cannot send a direct message to yourself.")
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", chatPayload(t, "dm", "hi", "Nobody"))
	expectStatus(resp, text, http.StatusBadRequest, "No player by that name.")
	resp, text = chatPost(t, nil, base, aliceAuth.Token, "", chatPayload(t, "dm", "hi", ""))
	expectStatus(resp, text, http.StatusBadRequest, "A direct message needs a recipient username.")
	// Text rules.
	for name, bad := range map[string]string{
		"empty":            "",
		"whitespace":       "   \t\n ",
		"newline":          "one\ntwo",
		"tab":              "one\ttwo",
		"control":          "bad\x00text",
		"too long":         strings.Repeat("a", 201),
		"too long unicode": strings.Repeat("é", 201),
	} {
		resp, text = chatPost(t, nil, base, aliceAuth.Token, "", chatPayload(t, "faction", bad, ""))
		if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, "Message must be 1 to 200 characters on one line.") {
			t.Fatalf("%s text: %d %s", name, resp.StatusCode, text)
		}
	}
	// 200 code points fit (two-byte runes included).
	m10 := bearerPost(aliceAuth.Token, "faction", strings.Repeat("é", 200), "")
	m11 := bearerPost(aliceAuth.Token, "faction", strings.Repeat("a", 200), "")
	if m10.Text != strings.Repeat("é", 200) || m11.Text != strings.Repeat("a", 200) {
		t.Fatalf("long messages: %q / %q", m10.Text, m11.Text)
	}

	// --- Visibility: faction, clan and DM channels; no cross-leaks ---
	visibleIDs := func(client *http.Client, bearer string) []int64 {
		t.Helper()
		resp, text := chatGet(t, client, base, bearer, "")
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET chat: %d %s", resp.StatusCode, text)
		}
		view := decodeChat(t, text)
		out := make([]int64, 0, len(view.Messages))
		for _, m := range view.Messages {
			out = append(out, m.ID)
		}
		return out
	}
	wantAlice := []int64{m1.ID, m3.ID, m4.ID, m6.ID, m7.ID, m8.ID, m9.ID, m10.ID, m11.ID}
	equalChatIDs(t, "Alice", visibleIDs(nil, aliceAuth.Token), wantAlice)
	equalChatIDs(t, "Bob", visibleIDs(nil, bob.Token), []int64{m1.ID, m3.ID, m4.ID, m6.ID, m7.ID, m10.ID, m11.ID})
	equalChatIDs(t, "Carol", visibleIDs(nil, carol.Token), []int64{m2.ID, m5.ID, m8.ID, m9.ID})
	equalChatIDs(t, "Eve", visibleIDs(nil, eve.Token), []int64{m1.ID, m10.ID, m11.ID})
	// Dave sees nothing, and the list is [] rather than null.
	resp, text = chatGet(t, nil, base, dave.Token, "")
	if resp.StatusCode != http.StatusOK || !strings.Contains(text, `"messages":[]`) || !strings.Contains(text, `"latest_id":0`) {
		t.Fatalf("Dave chat: %d %s", resp.StatusCode, text)
	}
	daveView := decodeChat(t, text)
	if daveView.Messages == nil || len(daveView.Messages) != 0 {
		t.Fatalf("Dave chat decoded: %+v", daveView)
	}

	// Cookie GET works too, with resolved usernames and zero/empty fields for non-DM.
	resp, text = chatGet(t, aliceClient, base, "", "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("cookie GET chat: %d %s", resp.StatusCode, text)
	}
	aliceView := decodeChat(t, text)
	if aliceView.LatestID != m11.ID || len(aliceView.Messages) != len(wantAlice) {
		t.Fatalf("Alice chat: latest=%d len=%d", aliceView.LatestID, len(aliceView.Messages))
	}
	for _, m := range aliceView.Messages {
		switch m.ID {
		case m3.ID:
			if m.Channel != "clan" || m.Faction != "" || m.ClanID != red.ID || m.SenderID != aliceID ||
				m.Sender != "Alice" || m.TargetID != 0 || m.Target != "" {
				t.Fatalf("visible clan message: %+v", m)
			}
		case m6.ID:
			if m.Channel != "dm" || m.Faction != "" || m.ClanID != 0 || m.Sender != "Alice" ||
				m.TargetID != bobID || m.Target != "Bob" {
				t.Fatalf("visible sent dm: %+v", m)
			}
		case m9.ID:
			if m.Channel != "dm" || m.SenderID != carolID || m.Sender != "Carol" ||
				m.TargetID != aliceID || m.Target != "Alice" {
				t.Fatalf("visible received dm: %+v", m)
			}
		}
	}
	for _, want := range []string{
		`"channel":"faction","faction":"communists","clan_id":0,"sender_id":`,
		`"sender":"Alice","target_id":0,"target":"","text":"cookie hello"`,
		`"channel":"clan","faction":"","clan_id":` + fmt.Sprint(red.ID),
		`"sender":"Alice","target_id":` + fmt.Sprint(bobID) + `,"target":"Bob","text":"hi bob"`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("chat JSON missing %q: %s", want, text)
		}
	}

	// --- after/limit paging over the visible set ---
	chatQuery := func(query string) chatView {
		t.Helper()
		resp, text := chatGet(t, nil, base, aliceAuth.Token, query)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET chat?%s: %d %s", query, resp.StatusCode, text)
		}
		return decodeChat(t, text)
	}
	idsOf := func(v chatView) []int64 {
		out := make([]int64, 0, len(v.Messages))
		for _, m := range v.Messages {
			out = append(out, m.ID)
		}
		return out
	}
	// after=0 returns the newest messages, ascending.
	v := chatQuery("after=0&limit=2")
	equalChatIDs(t, "Alice newest 2", idsOf(v), []int64{m10.ID, m11.ID})
	if v.LatestID != m11.ID {
		t.Fatalf("newest 2 latest_id: %d, want %d", v.LatestID, m11.ID)
	}
	// after>0 pages forward over visible messages only (m5 is not visible to Alice).
	v = chatQuery("after=" + fmt.Sprint(m3.ID) + "&limit=2")
	equalChatIDs(t, "Alice after m3", idsOf(v), []int64{m4.ID, m6.ID})
	if v.LatestID != m6.ID {
		t.Fatalf("after m3 latest_id: %d, want %d", v.LatestID, m6.ID)
	}
	v = chatQuery("after=" + fmt.Sprint(m9.ID) + "&limit=10")
	equalChatIDs(t, "Alice after m9", idsOf(v), []int64{m10.ID, m11.ID})
	if v.LatestID != m11.ID {
		t.Fatalf("after m9 latest_id: %d, want %d", v.LatestID, m11.ID)
	}
	v = chatQuery("after=" + fmt.Sprint(m11.ID))
	if v.Messages == nil || len(v.Messages) != 0 || v.LatestID != m11.ID {
		t.Fatalf("after last: %+v (latest %d)", v, v.LatestID)
	}
	v = chatQuery("after=0")
	equalChatIDs(t, "Alice default", idsOf(v), wantAlice)
	if v.LatestID != m11.ID {
		t.Fatalf("default latest_id: %d", v.LatestID)
	}
	equalChatIDs(t, "Alice limit=0", idsOf(chatQuery("after=0&limit=0")), wantAlice)
	equalChatIDs(t, "Alice limit=500", idsOf(chatQuery("after=0&limit=500")), wantAlice)
	for _, query := range []string{"after=abc", "after=-1", "limit=abc"} {
		resp, text := chatGet(t, nil, base, aliceAuth.Token, query)
		if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, `"error"`) {
			t.Errorf("GET chat?%s: got %d %s, want 400 with error", query, resp.StatusCode, text)
		}
	}

	// --- Leaving a clan hides its old clan messages from the member ---
	if err := st.LeaveClan(ctx, bobID); err != nil {
		t.Fatal(err)
	}
	equalChatIDs(t, "Bob after leaving", visibleIDs(nil, bob.Token), []int64{m1.ID, m6.ID, m7.ID, m10.ID, m11.ID})
	equalChatIDs(t, "Alice after Bob left", visibleIDs(nil, aliceAuth.Token), wantAlice)

	// --- The existing /api/social management response stays compatible ---
	req, _ := http.NewRequest("GET", base+"/api/social", nil)
	req.Header.Set("Authorization", "Bearer "+aliceAuth.Token)
	socialResp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	socialText := body(t, socialResp)
	if socialResp.StatusCode != http.StatusOK || !strings.Contains(socialText, `"friends":[`) ||
		!strings.Contains(socialText, `"incoming_requests":[]`) || !strings.Contains(socialText, `"clan":{`) {
		t.Fatalf("existing /api/social: %d %s", socialResp.StatusCode, socialText)
	}
}

func TestSocialChatPagingAPIAndMessageShape(t *testing.T) {
	ts, _, st := newTestServer(t)
	base := ts.URL
	ctx := context.Background()
	now := time.Now().Unix()
	aliceClient, aliceAuth := webRegister(t, ts, "Alice")
	if err := st.SaveProfile(ctx, aliceAuth.Account.ID, store.FactionCommunists, "", "", now); err != nil {
		t.Fatal(err)
	}
	send := func(text string) chatMessageView {
		t.Helper()
		resp, bodyText := chatPost(t, nil, base, aliceAuth.Token, "", chatPayload(t, "faction", text, ""))
		return expectChatMessage(t, resp, bodyText, http.StatusCreated)
	}
	var ids []int64
	for _, text := range []string{"one", "two", "three", "four", "five"} {
		m := send(text)
		ids = append(ids, m.ID)
	}
	chatQuery := func(query string) (chatView, string) {
		t.Helper()
		resp, text := chatGet(t, aliceClient, base, "", query)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET chat?%s: %d %s", query, resp.StatusCode, text)
		}
		return decodeChat(t, text), text
	}
	idsOf := func(v chatView) []int64 {
		out := make([]int64, 0, len(v.Messages))
		for _, m := range v.Messages {
			out = append(out, m.ID)
		}
		return out
	}

	// Default view: every message ascending, latest_id highest, exact JSON field names.
	v, raw := chatQuery("")
	equalChatIDs(t, "default", idsOf(v), ids)
	if v.LatestID != ids[4] {
		t.Fatalf("default latest_id: %d, want %d", v.LatestID, ids[4])
	}
	for _, want := range []string{
		`"messages":[{"id":1,"channel":"faction","faction":"communists","clan_id":0,"sender_id":`,
		`"sender":"Alice","target_id":0,"target":"","text":"one","created_at":`,
		`{"latest_id":5,"messages":[`,
	} {
		if !strings.Contains(raw, want) {
			t.Errorf("chat JSON missing %q: %s", want, raw)
		}
	}
	if v.Messages[0].Text != "one" || v.Messages[0].CreatedAt <= 0 || v.Messages[0].Faction != store.FactionCommunists {
		t.Fatalf("first message: %+v", v.Messages[0])
	}

	// after=0: newest `limit`, ascending; latest_id is the highest returned.
	v, _ = chatQuery("after=0&limit=2")
	equalChatIDs(t, "newest 2", idsOf(v), []int64{ids[3], ids[4]})
	if v.LatestID != ids[4] {
		t.Fatalf("newest 2 latest_id: %d", v.LatestID)
	}
	// after>0: messages with id > after, ascending.
	v, _ = chatQuery("after=3&limit=2")
	equalChatIDs(t, "after 3 limit 2", idsOf(v), []int64{ids[3], ids[4]})
	if v.LatestID != ids[4] {
		t.Fatalf("after 3 latest_id: %d", v.LatestID)
	}
	v, _ = chatQuery("after=2")
	if len(v.Messages) != 3 || v.Messages[0].ID != ids[2] || v.Messages[1].ID != ids[3] || v.Messages[2].ID != ids[4] || v.LatestID != ids[4] {
		t.Fatalf("after 2: %+v latest=%d", idsOf(v), v.LatestID)
	}
	// Nothing newer: empty array and latest_id echoes after.
	v, raw = chatQuery("after=5")
	if v.Messages == nil || len(v.Messages) != 0 || v.LatestID != 5 || !strings.Contains(raw, `"messages":[]`) || !strings.Contains(raw, `"latest_id":5`) {
		t.Fatalf("after last: %+v %s", v, raw)
	}
	v, _ = chatQuery("after=999")
	if len(v.Messages) != 0 || v.LatestID != 999 {
		t.Fatalf("after 999: %+v latest=%d", idsOf(v), v.LatestID)
	}
	// limit defaults to 50 (0 or negative) and is capped at 100.
	for _, query := range []string{"after=0&limit=0", "after=0&limit=500", "after=0&limit=-2"} {
		v, _ = chatQuery(query)
		equalChatIDs(t, query, idsOf(v), ids)
	}
	for _, query := range []string{"after=abc", "after=-1", "limit=abc"} {
		resp, text := chatGet(t, nil, base, aliceAuth.Token, query)
		if resp.StatusCode != http.StatusBadRequest || !strings.Contains(text, `"error"`) {
			t.Errorf("GET chat?%s: got %d %s, want 400 with error", query, resp.StatusCode, text)
		}
	}
}
