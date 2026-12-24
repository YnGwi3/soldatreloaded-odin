package web

import (
	"html/template"
	"net/http"
	"strings"
)

// The quick-start guide: how to get into the game, join the public gather queue in the
// game and play deathmatch while the queue fills. It is written for players who arrive
// from the Discord queue posts, in English, Spanish and Japanese; the screenshots are
// the same in every language and the in-game labels stay in English.

type guideGlance struct {
	Num   string
	Label string
}

type guideStep struct {
	Num           string
	Title         string
	Body          template.HTML
	Note          template.HTML
	Image         string
	ImageAlt      string
	ImageW        int
	ImageH        int
	ImageClass    string
	Caption       template.HTML
	DetailImage   string
	DetailAlt     string
	DetailW       int
	DetailH       int
	DetailCaption template.HTML
}

type guideCopy struct {
	Eyebrow       string
	Heading       string
	Lede          string
	IntroNote     string
	Download      string
	CreateAccount string
	Handbook      string
	GlanceLabel   string
	Glance        []guideGlance
	Steps         []guideStep
	OutroTitle    string
	Outro         template.HTML
}

type guideData struct {
	Base
	Copy guideCopy
}

func guideHTML(s string) template.HTML { return template.HTML(s) }

// guideLang picks the page language: ?lang=en|es|ja (long names accepted), else the first
// of those the browser asks for, else English.
func guideLang(r *http.Request) string {
	switch strings.ToLower(strings.TrimSpace(r.URL.Query().Get("lang"))) {
	case "en", "english":
		return "en"
	case "es", "espanol", "español", "spanish":
		return "es"
	case "ja", "jp", "japanese":
		return "ja"
	}
	for _, part := range strings.Split(r.Header.Get("Accept-Language"), ",") {
		tag := strings.ToLower(strings.TrimSpace(strings.SplitN(part, ";", 2)[0]))
		switch {
		case strings.HasPrefix(tag, "es"):
			return "es"
		case strings.HasPrefix(tag, "ja"):
			return "ja"
		case strings.HasPrefix(tag, "en"):
			return "en"
		}
	}
	return "en"
}

func (s *Server) pageGuide(w http.ResponseWriter, r *http.Request) {
	lang := guideLang(r)
	title, description, copy := guideEnglish()
	switch lang {
	case "es":
		title, description, copy = guideSpanish()
	case "ja":
		title, description, copy = guideJapanese()
	default:
		lang = "en"
	}
	base := s.baseFor(w, r, title, description)
	base.Lang = lang
	s.render(w, r, "guide", http.StatusOK, guideData{Base: base, Copy: copy})
}

func guideEnglish() (title, description string, c guideCopy) {
	title = "Quick guide: enter the game, queue and play — Soldat Reloaded"
	description = "How to download Soldat Reloaded, sign in, join the public gather queue in the game and play deathmatch while you wait, with screenshots; available in English, Spanish and Japanese."
	c = guideCopy{
		Eyebrow:       "Quick start guide",
		Heading:       "Enter the game, join the queue, play while you wait",
		Lede:          "A short guide to the public 3v3 gather queue in Soldat Reloaded: download the game, sign in, queue inside the game, and play deathmatch while the queue fills. Screenshots are from the current game.",
		IntroNote:     "Click any screenshot to open it full size. The in-game buttons keep their English names in every language.",
		Download:      "Download the game",
		CreateAccount: "Create an account",
		Handbook:      "Full handbook",
		GlanceLabel:   "The short version",
		Glance: []guideGlance{
			{"1", "Download and launch the game"},
			{"2", "Sign in on the Gather page"},
			{"3", "Press JOIN PUBLIC GATHER"},
			{"4", "Press JOIN DEATHMATCH while you wait"},
		},
		Steps: []guideStep{
			{
				Num:   "01",
				Title: "Download the game and sign in",
				Body: guideHTML(`
<p>Get the latest client for Windows or Linux from the <a href="/downloads">Download page</a>. Unpack it and start <code>soldatreloaded-launcher</code> — on Linux, run <code>./soldatreloaded-launcher</code> inside the folder. The launcher updates the game to the newest release and starts it.</p>
<ul class="guide-list">
  <li>In the game, open <strong>Gather</strong> on the left.</li>
  <li>If you are not signed in, sign in there, or <a href="/register">create a free account</a> on the website first. The gather queue needs a signed-in account; guests can still play public deathmatch.</li>
  <li>You are ready when the Gather page shows your name under <strong>ACCOUNT</strong>.</li>
</ul>`),
				Image:    "/static/guide/step1-gather-page.png",
				ImageAlt: "The Gather page in Soldat Reloaded, with the JOIN PUBLIC GATHER button highlighted",
				ImageW:   1920,
				ImageH:   1080,
				Caption:  guideHTML(`The Gather page in the game. Sign in, then press <strong>JOIN PUBLIC GATHER</strong> (marked <span class="g-num">1</span>).`),
			},
			{
				Num:   "02",
				Title: "Join the public queue in the game",
				Body: guideHTML(`
<p>On the Gather page, press the orange <strong>JOIN PUBLIC GATHER</strong> button (<span class="g-num">1</span> in the screenshot above). The game connects to the public lobby and puts you in the queue; the button becomes <strong>LEAVE QUEUE</strong>.</p>
<p>You are now in the waiting room. Your place is shown as <code>PUBLIC GATHER QUEUE 2/6 · 4 left · you're in</code>. The public gather needs six signed-in players; you can queue alone and the queue fills as others join.</p>
<p>While connected you can open the full Gather page at any time with <strong>Esc</strong> → <strong>5 Settings</strong> → <strong>Gather</strong> (or <strong>GATHER MENU</strong> on the bar). That is the screen below: <span class="g-num">1</span> is your queue status and <span class="g-num">2</span> is the button to play deathmatch while you wait.</p>`),
				Note:     guideHTML(`<strong>Queue updates also appear on Discord.</strong> The <code>#testing</code> channel gets an <code>SR - Queue In-Game</code> post each time the public queue changes (see step 4). You cannot join the queue from Discord — joining and leaving happen in the game.`),
				Image:    "/static/guide/step2-gather-queue.png",
				ImageAlt: "The in-game Gather page while queued 2/6, with the queue status and JOIN DEATHMATCH highlighted",
				ImageW:   1920,
				ImageH:   1080,
				Caption:  guideHTML(`The in-game Gather page while queued (2/6). <span class="g-num">1</span> Queue status; <span class="g-num">2</span> JOIN DEATHMATCH.`),
			},
			{
				Num:   "03",
				Title: "Wait and play deathmatch",
				Body: guideHTML(`
<p>While the queue fills, press <strong>JOIN DEATHMATCH</strong> (<span class="g-num">2</span> above). You enter the public deathmatch and keep your place in the queue.</p>
<p>The bar at the top stays on screen while you play. It shows the queue count and names (for example <code>PUBLIC GATHER QUEUE 2/6 · 4 left · you're in</code>) and lets you leave the deathmatch or the queue. The bar is enlarged below the screenshot: <span class="g-num">1</span> is the queue and <span class="g-num">2</span> are LEAVE DEATHMATCH and LEAVE QUEUE.</p>
<p>Keep playing until six players are queued. A <strong>GATHER READY</strong> prompt then appears; press <strong>ACCEPT</strong> within 20 seconds. Players who have accepted are highlighted in green. If all six accept, the gather starts and the deathmatch ends; if someone declines or time runs out, the queue reopens and players who did not accept must wait 30 seconds before queueing again.</p>
<p>Changed your mind? <strong>LEAVE QUEUE</strong> gives up your place; <strong>LEAVE DEATHMATCH</strong> only stops the deathmatch and keeps you in the waiting room.</p>`),
				Image:         "/static/guide/step3-deathmatch.png",
				ImageAlt:      "Playing deathmatch in Soldat Reloaded with the public gather queue bar at the top",
				ImageW:        1920,
				ImageH:        1080,
				Caption:       guideHTML(`Playing deathmatch while still in the public queue. The queue bar stays at the top of the screen.`),
				DetailImage:   "/static/guide/step3-queue-bar.png",
				DetailAlt:     "Detail of the top bar showing the public gather queue and the LEAVE DEATHMATCH and LEAVE QUEUE buttons",
				DetailW:       1560,
				DetailH:       195,
				DetailCaption: guideHTML(`Top bar detail: <span class="g-num">1</span> public queue count and names; <span class="g-num">2</span> LEAVE DEATHMATCH and LEAVE QUEUE.`),
			},
			{
				Num:   "04",
				Title: "Check the queue on Discord #testing",
				Body: guideHTML(`
<p>The queue is also posted in the <strong>Better Soldat</strong> Discord's <code>#testing</code> channel. The <strong>SR - Queue In-Game</strong> app posts the current queue whenever it changes, for example <code>🇺🇸 SR Queue [ rattle, ... ]</code>.</p>
<p>Those messages are only notifications: <strong>you cannot add to the queue from Discord</strong> (<code>You cannot add to this queue from Discord.</code>). To join or leave, do it in the game as shown above.</p>
<p>The message's <strong>How to play</strong> and <strong>Download for Windows &amp; Linux</strong> links open the site. For the full rules, see the <a href="/tutorial">gather handbook</a>.</p>`),
				Image:      "/static/guide/discord-testing.png",
				ImageAlt:   "Discord #testing channel showing SR - Queue In-Game posts with the public queue",
				ImageW:     739,
				ImageH:     836,
				ImageClass: "is-portrait",
				Caption:    guideHTML(`The Discord <code>#testing</code> channel: SR - Queue In-Game shows who is in the public queue. Actual queueing happens in the game.`),
			},
		},
		OutroTitle: "When the gather starts",
		Outro: guideHTML(`
<p>Six players, 3v3, best of three, 10 minutes and 10 captures per map. Teams and the map vote start automatically once everyone accepts. If you are new to the rules, the <a href="/tutorial">full handbook</a> covers movement, roles, communication and the map pool.</p>
<p>Still waiting for players? Don't sit idle: <a href="/downloads">download the game</a>, sign in, queue up and hit <strong>JOIN DEATHMATCH</strong>.</p>`),
	}
	return
}

func guideSpanish() (title, description string, c guideCopy) {
	title = "Guía rápida: entra al juego, únete a la cola y juega — Soldat Reloaded"
	description = "Cómo descargar Soldat Reloaded, iniciar sesión, unirte a la cola del gather público dentro del juego y jugar deathmatch mientras esperas, con capturas y explicaciones en español."
	c = guideCopy{
		Eyebrow:       "Guía rápida",
		Heading:       "Entra al juego, únete a la cola y juega mientras esperas",
		Lede:          "Guía corta de la cola del gather público 3v3 de Soldat Reloaded: descarga el juego, inicia sesión, únete a la cola dentro del juego y juega deathmatch mientras se llena. Las capturas son del juego actual.",
		IntroNote:     "Haz clic en cualquier captura para abrirla a tamaño completo. Los botones del juego mantienen su nombre en inglés en todos los idiomas.",
		Download:      "Descargar el juego",
		CreateAccount: "Crear una cuenta",
		Handbook:      "Manual completo",
		GlanceLabel:   "En resumen",
		Glance: []guideGlance{
			{"1", "Descarga e inicia el juego"},
			{"2", "Inicia sesión en la página Gather"},
			{"3", "Pulsa JOIN PUBLIC GATHER"},
			{"4", "Pulsa JOIN DEATHMATCH mientras esperas"},
		},
		Steps: []guideStep{
			{
				Num:   "01",
				Title: "Descarga el juego e inicia sesión",
				Body: guideHTML(`
<p>Consigue el cliente más reciente para Windows o Linux en la <a href="/downloads">página de descargas</a>. Descomprímelo y ejecuta <code>soldatreloaded-launcher</code>; en Linux, <code>./soldatreloaded-launcher</code> dentro de la carpeta. El lanzador actualiza el juego a la última versión y lo abre.</p>
<ul class="guide-list">
  <li>Dentro del juego, abre <strong>Gather</strong> a la izquierda.</li>
  <li>Si no has iniciado sesión, hazlo ahí o <a href="/register">crea una cuenta gratis</a> primero en la web. La cola del gather requiere una cuenta con sesión iniciada; los invitados pueden jugar deathmatch público.</li>
  <li>Estás listo cuando la página Gather muestra tu nombre en <strong>ACCOUNT</strong>.</li>
</ul>`),
				Image:    "/static/guide/step1-gather-page.png",
				ImageAlt: "La página Gather de Soldat Reloaded, con el botón JOIN PUBLIC GATHER resaltado",
				ImageW:   1920,
				ImageH:   1080,
				Caption:  guideHTML(`La página Gather del juego. Inicia sesión y pulsa <strong>JOIN PUBLIC GATHER</strong> (marcado con <span class="g-num">1</span>).`),
			},
			{
				Num:   "02",
				Title: "Únete a la cola pública dentro del juego",
				Body: guideHTML(`
<p>En la página Gather, pulsa el botón naranja <strong>JOIN PUBLIC GATHER</strong> (<span class="g-num">1</span> en la captura anterior). El juego se conecta al lobby público y te mete en la cola; el botón pasa a ser <strong>LEAVE QUEUE</strong>.</p>
<p>Ya estás en la sala de espera. Tu posición se muestra como <code>PUBLIC GATHER QUEUE 2/6 · 4 left · you're in</code>. El gather público necesita seis jugadores con sesión iniciada; puedes entrar solo y la cola se llena a medida que se unen otros.</p>
<p>Mientras estás conectado puedes abrir la página completa de Gather en cualquier momento con <strong>Esc</strong> → <strong>5 Settings</strong> → <strong>Gather</strong> (o <strong>GATHER MENU</strong> en la barra). Es la pantalla de abajo: <span class="g-num">1</span> es el estado de la cola y <span class="g-num">2</span> es el botón para jugar deathmatch mientras esperas.</p>`),
				Note:     guideHTML(`<strong>La cola también aparece en Discord.</strong> El canal <code>#testing</code> recibe un mensaje de <code>SR - Queue In-Game</code> cada vez que cambia la cola pública (paso 4). No se puede entrar en la cola desde Discord: unirse y salir se hace en el juego.`),
				Image:    "/static/guide/step2-gather-queue.png",
				ImageAlt: "La página Gather del juego con la cola 2/6, el estado de la cola y JOIN DEATHMATCH resaltados",
				ImageW:   1920,
				ImageH:   1080,
				Caption:  guideHTML(`La página Gather del juego con la cola activa (2/6). <span class="g-num">1</span> Estado de la cola; <span class="g-num">2</span> JOIN DEATHMATCH.`),
			},
			{
				Num:   "03",
				Title: "Espera y juega deathmatch",
				Body: guideHTML(`
<p>Mientras se llena la cola, pulsa <strong>JOIN DEATHMATCH</strong> (<span class="g-num">2</span> arriba). Entras al deathmatch público y conservas tu puesto en la cola.</p>
<p>La barra superior sigue en pantalla mientras juegas. Muestra el número y los nombres de la cola (por ejemplo <code>PUBLIC GATHER QUEUE 2/6 · 4 left · you're in</code>) y permite salir del deathmatch o de la cola. La barra está ampliada debajo de la captura: <span class="g-num">1</span> es la cola y <span class="g-num">2</span> son LEAVE DEATHMATCH y LEAVE QUEUE.</p>
<p>Sigue jugando hasta que haya seis jugadores en cola. Entonces aparece el aviso <strong>GATHER READY</strong>; pulsa <strong>ACCEPT</strong> en menos de 20 segundos. Los jugadores que aceptan se resaltan en verde. Si los seis aceptan, empieza el gather y termina el deathmatch; si alguien rechaza o se agota el tiempo, la cola se reabre y quienes no aceptaron deben esperar 30 segundos para volver a entrar.</p>
<p>¿Cambias de opinión? <strong>LEAVE QUEUE</strong> abandona tu puesto; <strong>LEAVE DEATHMATCH</strong> solo detiene el deathmatch y te deja en la sala de espera.</p>`),
				Image:         "/static/guide/step3-deathmatch.png",
				ImageAlt:      "Jugando deathmatch en Soldat Reloaded con la barra de la cola del gather público arriba",
				ImageW:        1920,
				ImageH:        1080,
				Caption:       guideHTML(`Jugando deathmatch mientras sigues en la cola pública. La barra de la cola permanece arriba.`),
				DetailImage:   "/static/guide/step3-queue-bar.png",
				DetailAlt:     "Detalle de la barra superior con la cola del gather público y los botones LEAVE DEATHMATCH y LEAVE QUEUE",
				DetailW:       1560,
				DetailH:       195,
				DetailCaption: guideHTML(`Detalle de la barra superior: <span class="g-num">1</span> cantidad y nombres en la cola pública; <span class="g-num">2</span> LEAVE DEATHMATCH y LEAVE QUEUE.`),
			},
			{
				Num:   "04",
				Title: "Consulta la cola en Discord #testing",
				Body: guideHTML(`
<p>La cola también se publica en el canal <code>#testing</code> del Discord de <strong>Better Soldat</strong>. La aplicación <strong>SR - Queue In-Game</strong> publica la cola actual cada vez que cambia, por ejemplo <code>🇺🇸 SR Queue [ rattle, ... ]</code>.</p>
<p>Esos mensajes son solo avisos: <strong>no puedes añadirte a la cola desde Discord</strong> (<code>You cannot add to this queue from Discord.</code>). Para entrar o salir, hazlo en el juego como se explica arriba.</p>
<p>Los enlaces <strong>How to play</strong> y <strong>Download for Windows &amp; Linux</strong> del mensaje abren la web. Para las reglas completas, consulta el <a href="/tutorial">manual del gather</a>.</p>`),
				Image:      "/static/guide/discord-testing.png",
				ImageAlt:   "Canal #testing de Discord con los mensajes de SR - Queue In-Game y la cola pública",
				ImageW:     739,
				ImageH:     836,
				ImageClass: "is-portrait",
				Caption:    guideHTML(`El canal <code>#testing</code> de Discord: SR - Queue In-Game muestra quién está en la cola pública. La cola se gestiona en el juego.`),
			},
		},
		OutroTitle: "Cuando empieza el gather",
		Outro: guideHTML(`
<p>Seis jugadores, 3v3, al mejor de tres, 10 minutos y 10 capturas por mapa. Los equipos y la votación del mapa empiezan automáticamente cuando todos aceptan. Si eres nuevo en las reglas, el <a href="/tutorial">manual completo</a> explica movimiento, roles, comunicación y el mapa pool.</p>
<p>¿Aún faltan jugadores? No te quedes esperando: <a href="/downloads">descarga el juego</a>, inicia sesión, entra en la cola y pulsa <strong>JOIN DEATHMATCH</strong>.</p>`),
	}
	return
}

func guideJapanese() (title, description string, c guideCopy) {
	title = "クイックガイド：ゲームに入ってキューに並び、待つ間にデスマッチ — Soldat Reloaded"
	description = "Soldat Reloaded のダウンロード、サインイン、ゲーム内での公開ガチューキューへの参加、待ち時間のデスマッチの遊び方をスクリーンショット付きで解説します。"
	c = guideCopy{
		Eyebrow:       "クイックスタートガイド",
		Heading:       "ゲームに入ってキューに並び、待つ間にデスマッチを楽しむ",
		Lede:          "Soldat Reloaded の公開 3v3 ガチュー（Gather）のキューに参加するための短いガイドです。ゲームをダウンロードしてサインインし、ゲーム内でキューに並び、埋まるまでの間にデスマッチをプレイします。スクリーンショットは現行のゲームのものです。",
		IntroNote:     "スクリーンショットはクリックすると原寸で開きます。ゲーム内のボタン名は、どの言語でも英語の表記のままです。",
		Download:      "ゲームをダウンロード",
		CreateAccount: "アカウントを作成",
		Handbook:      "詳しいマニュアル",
		GlanceLabel:   "流れをひとことで",
		Glance: []guideGlance{
			{"1", "ゲームをダウンロードして起動"},
			{"2", "Gather ページでサインイン"},
			{"3", "JOIN PUBLIC GATHER を押す"},
			{"4", "待つ間は JOIN DEATHMATCH で遊ぶ"},
		},
		Steps: []guideStep{
			{
				Num:   "01",
				Title: "ゲームをダウンロードしてサインインする",
				Body: guideHTML(`
<p>Windows または Linux 用の最新クライアントを<a href="/downloads">ダウンロードページ</a>から入手します。展開したら <code>soldatreloaded-launcher</code> を起動します（Linux ではフォルダ内で <code>./soldatreloaded-launcher</code> を実行）。ランチャーが最新リリースに更新してゲームを起動します。</p>
<ul class="guide-list">
  <li>ゲーム内で左側の <strong>Gather</strong> を開きます。</li>
  <li>サインインしていない場合はそこでサインインするか、先にウェブサイトで<a href="/register">無料アカウントを作成</a>してください。ガチューのキューにはサインイン済みのアカウントが必要です。ゲストでも公開デスマッチはプレイできます。</li>
  <li>Gather ページの <strong>ACCOUNT</strong> に自分の名前が表示されていれば準備完了です。</li>
</ul>`),
				Image:    "/static/guide/step1-gather-page.png",
				ImageAlt: "Soldat Reloaded の Gather ページ。JOIN PUBLIC GATHER ボタンが強調表示されている",
				ImageW:   1920,
				ImageH:   1080,
				Caption:  guideHTML(`ゲーム内の Gather ページ。サインインしたら <strong>JOIN PUBLIC GATHER</strong>（<span class="g-num">1</span>）を押します。`),
			},
			{
				Num:   "02",
				Title: "公開キューに参加する",
				Body: guideHTML(`
<p>Gather ページでオレンジ色の <strong>JOIN PUBLIC GATHER</strong> ボタン（上のスクリーンショットの <span class="g-num">1</span>）を押します。ゲームが公開ロビーに接続してキューに入り、ボタンは <strong>LEAVE QUEUE</strong> に変わります。</p>
<p>待機ルームに入りました。自分の順番は <code>PUBLIC GATHER QUEUE 2/6 · 4 left · you're in</code> のように表示されます。公開ガチューはサインイン済みの6人で成立します。1人でも並べ、他のプレイヤーが参加するにつれて埋まっていきます。</p>
<p>接続中はいつでも <strong>Esc</strong> → <strong>5 Settings</strong> → <strong>Gather</strong>（またはバーの <strong>GATHER MENU</strong>）で Gather ページ全体を開けます。下の画面では、<span class="g-num">1</span> がキューの状況、<span class="g-num">2</span> が待つ間にデスマッチを始めるボタンです。</p>`),
				Note:     guideHTML(`<strong>Discord でもキューを確認できます。</strong> <code>#testing</code> チャンネルには、公開キューの変化ごとに <code>SR - Queue In-Game</code> の投稿が届きます（手順4）。ただし、Discord からキューに参加することはできません。参加と退出はゲーム内で行います。`),
				Image:    "/static/guide/step2-gather-queue.png",
				ImageAlt: "キュー 2/6 の状態のゲーム内 Gather ページ。キューの状況と JOIN DEATHMATCH が強調表示されている",
				ImageW:   1920,
				ImageH:   1080,
				Caption:  guideHTML(`キュー待機中のゲーム内 Gather ページ（2/6）。<span class="g-num">1</span> キューの状況、<span class="g-num">2</span> JOIN DEATHMATCH。`),
			},
			{
				Num:   "03",
				Title: "待つ間はデスマッチで遊ぶ",
				Body: guideHTML(`
<p>キューが埋まるまでの間、<strong>JOIN DEATHMATCH</strong>（上の <span class="g-num">2</span>）を押します。公開デスマッチに入り、キューの順番はそのまま残ります。</p>
<p>プレイ中も画面上部のバーが表示されたままです。キュー人数と名前（例：<code>PUBLIC GATHER QUEUE 2/6 · 4 left · you're in</code>）が表示され、デスマッチやキューから抜けることもできます。バーはスクリーンショットの下に拡大しています（<span class="g-num">1</span> キュー、<span class="g-num">2</span> LEAVE DEATHMATCH / LEAVE QUEUE）。</p>
<p>6人がキューに並ぶまでデスマッチを続けられます。6人が揃うと <strong>GATHER READY</strong> の確認が表示されるので、20秒以内に <strong>ACCEPT</strong> を押します。承認したプレイヤーは緑色で表示されます。6人全員が承認するとガチューが始まり、デスマッチは終了します。誰かが拒否した場合や時間切れになった場合はキューが再び開き、承認しなかったプレイヤーは30秒間キューに並べません。</p>
<p>やめたい場合は <strong>LEAVE QUEUE</strong> で順番を取り消せます。<strong>LEAVE DEATHMATCH</strong> はデスマッチだけをやめて待機ルームに残ります。</p>`),
				Image:         "/static/guide/step3-deathmatch.png",
				ImageAlt:      "デスマッチをプレイ中の Soldat Reloaded。画面上部に公開ガチューのキューバーが表示されている",
				ImageW:        1920,
				ImageH:        1080,
				Caption:       guideHTML(`公開ガチューのキューに入ったままデスマッチをプレイしている画面。キューを示すバーが画面上部に残ります。`),
				DetailImage:   "/static/guide/step3-queue-bar.png",
				DetailAlt:     "上部バーの拡大。公開ガチューのキューと LEAVE DEATHMATCH / LEAVE QUEUE ボタンが表示されている",
				DetailW:       1560,
				DetailH:       195,
				DetailCaption: guideHTML(`上部バーの拡大：<span class="g-num">1</span> 公開キューの人数と名前、<span class="g-num">2</span> LEAVE DEATHMATCH と LEAVE QUEUE。`),
			},
			{
				Num:   "04",
				Title: "Discord の #testing でキューを確認する",
				Body: guideHTML(`
<p>キューは <strong>Better Soldat</strong> の Discord サーバーの <code>#testing</code> チャンネルにも表示されます。<strong>SR - Queue In-Game</strong> アプリがキューの変化ごとに現在の状態を投稿します（例：<code>🇺🇸 SR Queue [ rattle, ... ]</code>）。</p>
<p>これらの投稿は通知だけです。<strong>Discord からキューに追加することはできません</strong>（<code>You cannot add to this queue from Discord.</code>）。参加・退出は上で説明したようにゲーム内で行ってください。</p>
<p>投稿内の <strong>How to play</strong> と <strong>Download for Windows &amp; Linux</strong> のリンクからサイトを開けます。ルールの詳細は<a href="/tutorial">ガチューハンドブック</a>をご覧ください。</p>`),
				Image:      "/static/guide/discord-testing.png",
				ImageAlt:   "Discord の #testing チャンネル。SR - Queue In-Game の投稿で公開キューの参加者が表示されている",
				ImageW:     739,
				ImageH:     836,
				ImageClass: "is-portrait",
				Caption:    guideHTML(`Discord の <code>#testing</code> チャンネル。SR - Queue In-Game が公開キューの参加者を表示します。実際のキューの操作はゲーム内で行います。`),
			},
		},
		OutroTitle: "ガチュー開始時",
		Outro: guideHTML(`
<p>6人で 3v3、3本勝負、1マップ10分・10キャプチャ。全員が承認すると、チーム分けとマップ投票が自動で始まります。ルールが初めての方は、<a href="/tutorial">詳しいマニュアル</a>で移動、役割、コミュニケーション、マッププールを確認できます。</p>
<p>まだ人数が足りませんか？待っている間は<a href="/downloads">ゲームをダウンロード</a>してサインインし、キューに並んで <strong>JOIN DEATHMATCH</strong> を押しましょう。</p>`),
	}
	return
}
