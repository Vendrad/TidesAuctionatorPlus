# Shared by the hooks and copy-to-game. Source it, then call find_wow_folder.
#
# find_wow_folder sets $repo to the repo's folder and $game to the game's _forever_ folder.
# It looks in this order:
#   1. The folder set with: git config tides.wowPath "C:/Program Files (x86)/World of Warcraft/_forever_"
#   2. The install this repo is in, when it's cloned into Interface/AddOns.
#   3. The default install folders on Windows (from Git for Windows or WSL) and macOS.
# Git for Windows runs hooks with its own shell, where C:\ is /c/. In WSL, C:\ is /mnt/c/.

# Prints the first folder that has a WTF/Account folder inside it.
first_game_folder() {
  for folder in "$@"; do
    if [ -n "$folder" ] && [ -d "$folder/WTF/Account" ]; then
      echo "$folder"
      return 0
    fi
  done
  return 1
}

# Returns 1, after saying why, if the folder can't be found.
find_wow_folder() {
  repo=$(git rev-parse --show-toplevel) || return 1

  configured=$(git config --get tides.wowPath)
  # Accepts C:\... paths, converting them for Git for Windows or WSL.
  case "$configured" in
    [A-Za-z]:*)
      if command -v cygpath >/dev/null 2>&1; then
        configured=$(cygpath -u "$configured")
      elif command -v wslpath >/dev/null 2>&1; then
        configured=$(wslpath -u "$configured")
      fi
      ;;
  esac

  # A folder that was set is the only one used, so a wrong setting isn't hidden by a fallback.
  if [ -n "$configured" ]; then
    game=$(first_game_folder "$configured")
  else
    game=$(first_game_folder \
      "$repo/../../.." \
      "/c/Program Files (x86)/World of Warcraft/_forever_" \
      "/c/Program Files/World of Warcraft/_forever_" \
      "/mnt/c/Program Files (x86)/World of Warcraft/_forever_" \
      "/mnt/c/Program Files/World of Warcraft/_forever_" \
      "/Applications/World of Warcraft/_forever_")
  fi

  if [ -z "$game" ]; then
    echo "TidesAuctionatorPlus: couldn't find the World of Warcraft _forever_ folder." >&2
    echo "Set it with: git config tides.wowPath \"<path to _forever_>\"" >&2
    if [ -n "$configured" ]; then
      echo "(tides.wowPath is set to \"$configured\", which has no WTF/Account folder.)" >&2
    fi
    return 1
  fi
}

# Whether the game seems to be running. It saves its data when you log out, which would
# replace a file copied in while it runs.
game_is_running() {
  if command -v tasklist.exe >/dev/null 2>&1; then
    tasklist.exe 2>/dev/null | grep -qi '^wow' # WSL
  elif command -v tasklist >/dev/null 2>&1; then
    tasklist 2>/dev/null | grep -qi '^wow' # Git for Windows
  else
    pgrep -f "_forever_/.*\.app/Contents/MacOS" >/dev/null 2>&1 # macOS
  fi
}

# The full AH scans (TidesAuctionatorPlusScans) share the saved data file with the sales
# data but never go into the repo, and copying the repo's file into the game keeps them.
# The game writes each saved variable as one top-level "Name = {" line followed by its
# contents, so a variable runs until the next such line.

# Prints the file without the scans.
without_scans() {
  awk '/^[A-Za-z_][A-Za-z0-9_]* = /{ skip = index($0, "TidesAuctionatorPlusScans = ") == 1 } !skip' "$1"
}

# Prints only the scans, or nothing if the file has none.
scans_only() {
  awk '/^[A-Za-z_][A-Za-z0-9_]* = /{ keep = index($0, "TidesAuctionatorPlusScans = ") == 1 } keep' "$1"
}
