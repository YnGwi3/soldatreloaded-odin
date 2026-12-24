# A release as a Discord webhook's message: one embed, in the menu's ember, titled with
# the version and linked to the release, its notes as the description, and the game's
# downloads for each platform; the game's icon is the sender's avatar. Run over `gh release view
# --json name,tagName,url,body,publishedAt,isPrerelease,assets` (discord-notify.yml).
#
# The notes are the release body (the tag's body, docs/git.md, Releases), written as plain text for
# git: their first line names the release, which the title already does, so it goes;
# their lines are wrapped with an indent under each "- ", which Discord would show as
# broken lines, so they are joined; their headings (Added, Fixed, For hosts...) are made
# bold, and "Changes since 0.10.1" small. An embed's description holds 4096 characters:
# a longer one is cut, and the rest is a link away. $ENV.NOTES, $ENV.TITLE and
# $ENV.DOWNLOAD, when set, stand in for the notes, the title and the line under the
# downloads: an announcement written by hand (discord-notify.yml's inputs).

def notes:
  gsub("\r"; "")
  | sub("^Soldat Reloaded v?[0-9][^\n]*\n+"; "")
  | gsub("\n +(?<rest>[^ \n-])"; " \(.rest)")
  | gsub("(?m)^(?<h>Added|Changed|Fixed|Removed|Notes|Features|Bug fixes|Breaking changes|For hosts|Download this version by hand)$"; "**\(.h)**")
  | gsub("(?m)^(?<l>Changes since [^\n]+)$"; "-# \(.l)")
  | gsub("^\\s+|\\s+$"; "");

def cut($url):
  if length > 3900 then .[0:3850] + "…\n\n[Read the rest on GitHub](\($url))" else . end;

# the game itself for each platform: not the server's
def downloads:
  [.assets | sort_by(.name | test("windows") | not) | .[]
   | select((.name | test("\\.(zip|tar\\.gz)$")) and (.name | test("-(patch|server)\\.") | not))
   | "[\(if (.name | test("windows")) then "Windows" else "Linux" end)](\(.url))"]
  | join("  ·  ");

. as $r
# the files as the release's tag has them, not main's: the URL is new with each release,
# so neither GitHub's raw cache nor Discord's can hand back an older icon
| ($ENV.REPO_RAW // "https://raw.githubusercontent.com/tin0ob/soldatreloaded/\($r.tagName)") as $raw
| (if ($ENV.NOTES // "") != "" then $ENV.NOTES else $r.body end) as $body
| (if ($ENV.TITLE // "") != "" then $ENV.TITLE
   else "Soldat Reloaded \($r.tagName)\(if $r.isPrerelease then " (pre-release)" else "" end) is out" end) as $title
| {
    username: "Soldat Reloaded",
    avatar_url: "\($raw)/assets/data/icon.png",
    embeds: [{
      title: $title,
      url: $r.url,
      color: 15224862,
      description: ($body | notes | cut($r.url)),
      fields: [{
        name: "Download",
        value: ((($r | downloads) | if . == "" then "" else . + "\n" end)
                + (if ($ENV.DOWNLOAD // "") != "" then $ENV.DOWNLOAD
                   else "Already playing? Run soldatreloaded-launcher: it updates the game to this version." end))
      }],
      footer: {text: "tin0ob/soldatreloaded"},
      timestamp: $r.publishedAt
    }]
  }
