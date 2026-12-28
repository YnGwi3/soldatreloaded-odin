package web

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"soldatreloaded/platform/internal/store"
)

// Community news rules. The eight official news items live in newsList below; registered
// players write rows in the news table. Official and community items carry UTC publication
// timestamps and are merged newest first by day and hour. The web layer owns validation so
// the API and the website form enforce the same limits.
const (
	// officialNewsIDBase is the first id of the official items. Community rows use the
	// news table's positive ids, so official ids starting at 1000001 never collide with
	// them and anchors/keys stay unique.
	officialNewsIDBase = 1000001

	newsTitleMinRunes = 3
	newsTitleMaxRunes = 100
	newsTagDefault    = "Community"
	newsTagMaxRunes   = 24
	newsBodyMaxRunes  = 4000

	// maxNewsPostBody caps the JSON body of POST /api/news (4000 runes is at most 16 KiB
	// of UTF-8 plus the JSON envelope).
	maxNewsPostBody = 64 << 10
)

// newsItem is one entry of the news list: the official stories and the community rows
// share the same JSON contract, which feeds the website's /news page and the game client's
// GET /api/news. The first five fields are the original contract, kept for compatibility;
// author/account_id/created_at/official/mine were added with community news. Date is the
// UTC publication day and hour ("28 Dec 2026 14:00 UTC"), and CreatedAt is the exact Unix
// time both official and community items sort by.
type newsItem struct {
	ID        int64  `json:"id"`
	Title     string `json:"title"`
	Tag       string `json:"tag"`
	Body      string `json:"body"`
	Date      string `json:"date"`
	Author    string `json:"author"`
	AccountID int64  `json:"account_id"`
	CreatedAt int64  `json:"created_at"`
	Official  bool   `json:"official"`
	Mine      bool   `json:"mine"`
}

// newsBody joins the paragraphs of an item's body with a blank line. The website splits on
// the blank line to render one <p> per paragraph; the client wraps the plain text itself.
func newsBody(paragraphs ...string) string { return strings.Join(paragraphs, "\n\n") }

// newsTime is an official story's UTC publication time.
func newsTime(year int, month time.Month, day, hour, minute int) time.Time {
	return time.Date(year, month, day, hour, minute, 0, 0, time.UTC)
}

// officialNewsItem builds one official story: its publication time is also its display
// date and ordering key.
func officialNewsItem(id int64, published time.Time, tag, title string, paragraphs ...string) newsItem {
	return newsItem{
		ID:        id,
		Title:     title,
		Tag:       tag,
		Body:      newsBody(paragraphs...),
		Date:      formatDateTime(published.Unix()),
		Author:    "Soldat Reloaded",
		CreatedAt: published.Unix(),
		Official:  true,
	}
}

// sortNewsItems puts the newest item first by exact publication time (UTC seconds); two
// items published in the same second are ordered by their higher id first. Community and
// official items sort together, so two posts on the same day keep their hour order.
func sortNewsItems(items []newsItem) {
	sort.SliceStable(items, func(i, j int) bool {
		if items[i].CreatedAt != items[j].CreatedAt {
			return items[i].CreatedAt > items[j].CreatedAt
		}
		return items[i].ID > items[j].ID
	})
}

// newsList returns the eight official news items newest first. Their wording is plain
// text only: both the API and the html/template-rendered page treat it as text, never as
// markup.
func newsList() []newsItem {
	items := []newsItem{
		officialNewsItem(officialNewsIDBase+7, newsTime(2026, time.December, 28, 14, 0), "Mental health",
			"Nico is alive: a correction, Mint restored, and a word about mental health",
			"We owe you a correction, and an apology. Earlier this month we published a memorial saying that Nico, the Mint player, had passed away. That was wrong. Nico is alive: he attempted suicide and survived. We are deeply sorry for the error and for the hurt it caused Nico, his family, his friends and everyone who read it.",
			"We have restored ctf_Mint to its original assets and removed the memorial textures and the tribute text from the map and its description. Mint plays as it did before; it is not a memorial. Nico is still here with us.",
			"This is also a moment to talk about mental health. If you are struggling, please reach out to someone you trust, your doctor or a crisis helpline. If you are in immediate danger, contact your local emergency number. Find A Helpline at findahelpline.com lists crisis services in many countries.",
			"Check in on your friends and teammates. A message can make a difference, and no one should carry this alone. Take care of yourselves and each other. — Soldat Reloaded",
		),
		officialNewsItem(officialNewsIDBase+6, newsTime(2026, time.December, 24, 20, 47), "Mach",
			"Mach is here: Soldat legend Stryker returns after 67 years and 70-plus protocols",
			"Stop everything and recalibrate your calendars. After 67 years away from the game — yes, sixty-seven, we checked the math twice and the math is still ridiculous — the Soldat legend formerly known as Stryker has returned. Sources close to the Belgian scene say he has spent the decades personally testing more than 70 different versions of the game, a number that sounds impossible until you remember this is the man who once argued with a packet-loss counter and won.",
			"Stryker, now working under the codename Mach, is described by people who definitely exist as a network protocol expert of terrifying calibre. He arrived from Belgium carrying a USB stick, three notebooks and the faint smell of fresh waffles, sat down, and asked one simple question: why should players choose between the past and the future when the server can speak both? Nobody had an answer. The servers simply nodded.",
			"That question became the Mach protocol: v0.14.0's wire, restored to the byte, living side by side with the current NMS protocol. One gather server speaks Mach, one speaks NMS. In the client's Gather page, a new PROTOCOL row lets players pick NMS (the default) or MACH before joining the public queue, and switching while connected hops to the other server's queue. The legend from Belgium has turned protocol archaeology into a feature.",
			"Witnesses report that when the first Mach handshake completed, the lobby briefly smelled of Belgian chocolate and every packet arrived exactly on time out of respect. Fan theories claim the number 67 comes from the years of experience, 70 from the protocols, and Belgium from the waffles. We cannot confirm any of these, because the sheer magnitude of the comeback has fried our fact-checking department.",
			"Welcome back, Stryker. We have prepared the servers, the waffles and the Mach wire. If you see him in game, say hello — he has probably already tested your protocol. This report was produced with maximum AI slop, a suspicious number of exclamation marks, and the journalistic rigour of a 2004 clan forum post that just discovered copy-paste.",
		),
		officialNewsItem(officialNewsIDBase+5, newsTime(2026, time.December, 23, 15, 0), "Legends",
			"Aveh is back: Soldat legend returns after 25 years to test the new game",
			"Stop everything and check the calendar. After 25 years away, Aveh — one of Soldat's original legends, a name whispered in old clan channels and carved into the ancient leaderboards — has returned to the game. Twenty-five years! That is not a comeback, that is an archaeological event.",
			"Witnesses report that the servers briefly lagged from the sheer aura of a player who predates the modern meta. Aveh didn't just log in to look around: he installed the new Soldat, jumped into a game, and gave feedback. No warm-up, no tutorial, no fear. Just a legend, a mouse, and a quarter-century of muscle memory.",
			"And the verdict from the ancient one? The new Soldat is worthy. The rope is smooth, the shurikens are spicy, and the old guard approves. That's the official story and we're sticking to it — you don't argue with someone who has been winning fights since before the map pool was young.",
			"Welcome back, Aveh. You have been away longer than some of our players have been alive, and the lobby is better with you in it. If you see him in a game, say hello — and if you have feedback too, the servers are open and the news box is right here. The legend's seat is always saved.",
			"This report was produced with maximum AI slop and the journalistic rigour of a 2004 clan forum post. Aveh, we salute you.",
		),
		officialNewsItem(officialNewsIDBase, newsTime(2026, time.December, 23, 11, 9), "Correction",
			"Correction: Nico is alive — our earlier memorial was wrong",
			"Earlier this month we published a memorial saying that Nico, the Mint player, had passed away. That was wrong: Nico is alive. He attempted suicide and survived. We are deeply sorry for the error and for the pain it caused Nico, his friends and family, and everyone who read it.",
			"We have removed the memorial from ctf_Mint and restored the map to its original assets. Our latest news post has the full correction and a message about mental health.",
		),
		officialNewsItem(officialNewsIDBase+1, newsTime(2026, time.December, 21, 12, 0), "Community",
			"Players are loving the new Soldat, rope and shurikens",
			"The new Soldat has arrived, and players are loving it. From the first rounds the feedback has been the same: this is the Soldat we fell in love with, only better.",
			"The rope is smoother and more responsive than ever, opening up routes and escapes that feel incredible to pull off. And the shurikens? Players cannot get enough of them: a fast, satisfying way to finish a fight and change the pace of a round.",
			"Whether you are swinging across the map or picking off a flag carrier from a distance, there has never been a better time to jump in. See you on the servers.",
		),
		officialNewsItem(officialNewsIDBase+2, newsTime(2026, time.December, 18, 12, 0), "Legends",
			"Cappy is back: SCTFL winner returns after 10 years away",
			"Some legends never really leave. After 10 years of inactivity, Cappy — an SCTFL winner and one of Soldat's true legends — is back in the game.",
			"What makes it even better? The level is untouched. Ten years without a single competitive round, and Cappy picks up right where he left off. It is as if he never missed a day.",
			"Welcome back, Cappy. The community is glad to have you home.",
		),
		officialNewsItem(officialNewsIDBase+3, newsTime(2026, time.December, 14, 12, 0), "Milestone",
			"Soldat reaches peak players never seen before",
			"Soldat has reached peak player numbers we have never seen before. The servers are alive, the lobbies are busy, and the community keeps growing.",
			"It is a testament to everyone who plays: the veterans coming back, the new players discovering the game for the first time, and everyone in between keeping the servers alive. Every match, every gather and every clip shared helps push those numbers higher.",
			"Thank you to everyone who has been playing. Let's keep it going.",
		),
		officialNewsItem(officialNewsIDBase+4, newsTime(2026, time.December, 11, 12, 0), "Map pool",
			"ctf_Mint.zip reuploaded: the old gostek were too big",
			"A quick fix for Mint, the small, slippery classic: ctf_Mint.zip has been reuploaded. The old archive's gostek were too big, so please replace your copy with the new download.",
			"The reuploaded ctf_Mint.zip is the one to use from now on. If you grabbed the old file, delete it and download Mint again. It plays exactly as it should.",
			"Update: ctf_Mint has since been restored to its original assets. The custom memorial textures were removed and the map is back to its original version; see our latest news for the correction and our message about mental health.",
		),
	}
	sortNewsItems(items)
	return items
}

// communityNewsItem turns a database row into the shared news item shape. created_at is
// rendered in UTC as "2 Jan 2006 15:04 UTC", matching the official items' date style.
func communityNewsItem(row store.NewsItem) newsItem {
	return newsItem{
		ID:        row.ID,
		Title:     row.Title,
		Tag:       row.Tag,
		Body:      row.Body,
		Date:      formatDateTime(row.CreatedAt),
		Author:    row.Author,
		AccountID: row.AccountID,
		CreatedAt: row.CreatedAt,
		Official:  false,
		Mine:      row.Mine,
	}
}

// newsItems returns the merged list newest first by exact publication time, mixing
// community rows with the eight official items so same-day posts keep their hour order.
// Mine is filled for the viewer (the bearer account on the API, the session account on
// the website).
func (s *Server) newsItems(ctx context.Context, account *store.Account) ([]newsItem, error) {
	viewerID := int64(0)
	if account != nil {
		viewerID = account.ID
	}
	community, err := s.store.ListNews(ctx, store.MaxNewsLimit, viewerID)
	if err != nil {
		return nil, err
	}
	official := newsList()
	items := make([]newsItem, 0, len(community)+len(official))
	for _, row := range community {
		items = append(items, communityNewsItem(row))
	}
	items = append(items, official...)
	sortNewsItems(items)
	return items, nil
}

// splitParagraphs turns a plain-text news body back into paragraphs for the website. Soft
// line breaks inside a paragraph collapse to a single space, matching how HTML wraps text.
func splitParagraphs(body string) []string {
	body = strings.ReplaceAll(body, "\r\n", "\n")
	chunks := strings.Split(body, "\n\n")
	out := make([]string, 0, len(chunks))
	for _, chunk := range chunks {
		if text := strings.Join(strings.Fields(chunk), " "); text != "" {
			out = append(out, text)
		}
	}
	return out
}

type newsItemView struct {
	newsItem
	Paragraphs []string
}

func newsViews(items []newsItem) []newsItemView {
	views := make([]newsItemView, 0, len(items))
	for _, item := range items {
		views = append(views, newsItemView{newsItem: item, Paragraphs: splitParagraphs(item.Body)})
	}
	return views
}

type newsResponse struct {
	Items        []newsItem  `json:"items"`
	FeaturedClip *store.Clip `json:"featured_clip"`
	Week         string      `json:"week"`
}

type newsPageData struct {
	Base
	Items    []newsItemView
	Featured featuredClipView
	Notice   string
	Error    string
}

// apiNews is GET /api/news: community and official news newest first by exact publication
// time (day and hour), plus the featured clip of the week and the current ISO week. The
// bearer token is optional; when present, community items' mine and the featured clip's
// mine/reported fields reflect that account.
func (s *Server) apiNews(w http.ResponseWriter, r *http.Request) {
	now := time.Now().Unix()
	week := store.ISOWeek(now)
	account := s.optionalBearerAccount(r)
	viewerID, reporter := s.clipViewerKey(r, account)
	featured, selectedWeek, err := s.store.ClipOfTheWeek(r.Context(), now, viewerID, reporter)
	if err != nil {
		// The official news is static; a database hiccup should not hide it.
		s.log.Error("api news featured clip", "err", err)
		featured = nil
	} else {
		week = selectedWeek
	}
	items, err := s.newsItems(r.Context(), account)
	if err != nil {
		// Keep serving the official items if the news table cannot be read.
		s.log.Error("api news list", "err", err)
		items = newsList()
	}
	writeJSON(w, http.StatusOK, newsResponse{Items: items, FeaturedClip: featured, Week: week})
}

// pageNews is GET /news: community news (with author links and the owner's delete form)
// and the eight official items, newest first by exact publication time, the featured clip
// card and the write-news form or sign-in link. It is open to guests.
func (s *Server) pageNews(w http.ResponseWriter, r *http.Request) {
	now := time.Now().Unix()
	week := store.ISOWeek(now)
	account := s.webAccount(r)
	viewerID, reporter := s.clipViewerKey(r, account)
	featured, selectedWeek, err := s.store.ClipOfTheWeek(r.Context(), now, viewerID, reporter)
	if err != nil {
		s.log.Error("news page featured clip", "err", err)
		featured = nil
	} else {
		week = selectedWeek
	}
	items, err := s.newsItems(r.Context(), account)
	if err != nil {
		s.log.Error("news page list", "err", err)
		items = newsList()
	}
	s.render(w, r, "news", http.StatusOK, newsPageData{
		Base:     s.baseFor(w, r, "News — Soldat Reloaded", "News and updates from Soldat Reloaded: community posts from players, a correction about Nico and a message about mental health, the new Soldat with rope and shurikens, Cappy's return, record player numbers and the original ctf_Mint."),
		Items:    newsViews(items),
		Featured: featuredClipView{Clip: featured, Week: week},
		Notice:   truncate(r.URL.Query().Get("notice"), 300),
		Error:    truncate(r.URL.Query().Get("error"), 300),
	})
}

type newsInput struct {
	Title string
	Tag   string
	Body  string
}

// normalizeNewsText normalises line endings and trims surrounding whitespace. Bodies use
// "\n\n" between paragraphs and the API contract is plain text.
func normalizeNewsText(text string) string {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	text = strings.ReplaceAll(text, "\r", "\n")
	return strings.TrimSpace(text)
}

// validateNewsInput trims the submitted fields, defaults an empty tag to "Community" and
// enforces the rune limits. An empty message means the input is valid.
func validateNewsInput(title, tag, body string) (newsInput, string) {
	in := newsInput{
		Title: normalizeNewsText(title),
		Tag:   normalizeNewsText(tag),
		Body:  normalizeNewsText(body),
	}
	if in.Tag == "" {
		in.Tag = newsTagDefault
	}
	if n := utf8.RuneCountInString(in.Title); n < newsTitleMinRunes || n > newsTitleMaxRunes {
		return in, "title must be 3 to 100 characters"
	}
	if n := utf8.RuneCountInString(in.Tag); n < 1 || n > newsTagMaxRunes {
		return in, "tag must be at most 24 characters"
	}
	if n := utf8.RuneCountInString(in.Body); n < 1 || n > newsBodyMaxRunes {
		return in, "body must be 1 to 4000 characters"
	}
	return in, ""
}

// newsIDFromRequest reads the positive {id} path value shared by the delete routes.
func newsIDFromRequest(r *http.Request) (int64, bool) {
	id, err := strconv.ParseInt(strings.TrimSpace(r.PathValue("id")), 10, 64)
	if err != nil || id <= 0 {
		return 0, false
	}
	return id, true
}

type newsCreateRequest struct {
	Title string `json:"title"`
	Tag   string `json:"tag"`
	Body  string `json:"body"`
}

type newsCreateResponse struct {
	Item newsItem `json:"item"`
}

// apiNewsCreate is POST /api/news: a signed-in player publishes a community news item.
// Unknown JSON fields and trailing data are rejected, like the other JSON endpoints.
func (s *Server) apiNewsCreate(w http.ResponseWriter, r *http.Request) {
	account, err := s.bearerAccount(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return
	}
	var req newsCreateRequest
	r.Body = http.MaxBytesReader(w, r.Body, maxNewsPostBody)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "send a JSON object with title, tag and body (no unknown fields)")
		return
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "send one JSON object")
		return
	}
	input, message := validateNewsInput(req.Title, req.Tag, req.Body)
	if message != "" {
		writeError(w, http.StatusBadRequest, message)
		return
	}
	now := time.Now().Unix()
	row, err := s.store.CreateNews(r.Context(), account.ID, account.Username, input.Tag, input.Title, input.Body, now)
	if err != nil {
		s.log.Error("create news", "err", err)
		writeError(w, http.StatusInternalServerError, "could not save the news item")
		return
	}
	writeJSON(w, http.StatusCreated, newsCreateResponse{Item: communityNewsItem(row)})
}

// apiNewsDelete is DELETE /api/news/{id}: only the bearer account that wrote the item may
// delete it. The owner gets 204, anyone else 403, and a missing or official item 404.
func (s *Server) apiNewsDelete(w http.ResponseWriter, r *http.Request) {
	account, err := s.bearerAccount(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "sign in first")
		return
	}
	id, ok := newsIDFromRequest(r)
	if !ok {
		writeError(w, http.StatusNotFound, "no such news item")
		return
	}
	err = s.store.DeleteNews(r.Context(), id, account.ID)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "no such news item")
		return
	}
	if errors.Is(err, store.ErrNotNewsOwner) {
		writeError(w, http.StatusForbidden, "you can only delete your own news")
		return
	}
	if err != nil {
		s.log.Error("delete news", "err", err)
		writeError(w, http.StatusInternalServerError, "could not delete the news item")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// newsPost is the website's POST /news form action: it needs the signed-in session cookie
// and a valid CSRF token, validates the same fields as the API and redirects back to /news
// with a notice or an error.
func (s *Server) newsPost(w http.ResponseWriter, r *http.Request) {
	account, ok := s.webAccountOrLogin(w, r, "/news")
	if !ok {
		return
	}
	if !s.validCSRF(r) {
		http.Error(w, "That form expired. Go back and try again.", http.StatusBadRequest)
		return
	}
	input, message := validateNewsInput(r.PostForm.Get("title"), r.PostForm.Get("tag"), r.PostForm.Get("body"))
	if message != "" {
		redirectWithMessage(w, r, "/news", "", "Could not publish the news: "+message+".")
		return
	}
	now := time.Now().Unix()
	if _, err := s.store.CreateNews(r.Context(), account.ID, account.Username, input.Tag, input.Title, input.Body, now); err != nil {
		s.log.Error("create news (website)", "err", err)
		redirectWithMessage(w, r, "/news", "", "Could not publish the news right now. Try again.")
		return
	}
	redirectWithMessage(w, r, "/news", "News published.", "")
}

// newsDeletePost is the website's POST /news/{id}/delete form action. It needs the
// signed-in session cookie, a valid CSRF token and ownership of the news item, then
// redirects back to /news with a notice or an error.
func (s *Server) newsDeletePost(w http.ResponseWriter, r *http.Request) {
	account, ok := s.webAccountOrLogin(w, r, "/news")
	if !ok {
		return
	}
	if !s.validCSRF(r) {
		http.Error(w, "That form expired. Go back and try again.", http.StatusBadRequest)
		return
	}
	id, ok := newsIDFromRequest(r)
	if !ok {
		redirectWithMessage(w, r, "/news", "", "That news item no longer exists.")
		return
	}
	err := s.store.DeleteNews(r.Context(), id, account.ID)
	if errors.Is(err, store.ErrNotFound) {
		redirectWithMessage(w, r, "/news", "", "That news item no longer exists.")
		return
	}
	if errors.Is(err, store.ErrNotNewsOwner) {
		redirectWithMessage(w, r, "/news", "", "You can only delete your own news.")
		return
	}
	if err != nil {
		s.log.Error("delete news (website)", "err", err)
		redirectWithMessage(w, r, "/news", "", "Could not delete the news item right now. Try again.")
		return
	}
	redirectWithMessage(w, r, "/news", "News item deleted.", "")
}
