music_play_file() {
  osascript - "$1" <<'APPLESCRIPT'
on run argv
  set f to POSIX file (item 1 of argv)
  tell application "Music" to play f
end run
APPLESCRIPT
}
