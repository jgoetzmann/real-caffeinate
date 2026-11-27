# real-caffeinate: blocks all sleep (including lid close) until Ctrl-C
#   -p  power-conscious mode: stops by itself after 5 minutes unplugged
real-caffeinate() {
  local power=0 limit=300 i watcher
  local -a args=("$@")
  # -p is ours, not caffeinate's: take it out of the leading options, but never out of a
  # command's own arguments (real-caffeinate -p make -p).
  for (( i = 1; i <= $#args; i++ )); do
    case $args[i] in
      -p) power=1; args[i]=(); (( i-- )) ;;
      -[tw]) (( i++ )) ;;  # these two take a value
      --) break ;;
      -*) ;;
      *) break ;;
    esac
  done

  # Set by the watcher once it has put sleep back itself.
  local restored=${TMPDIR:-/tmp}/real-caffeinate.$$.restored
  rm -f $restored

  sudo pmset -a disablesleep 1 || return 1
  local mode=
  (( power )) && mode=" Power-conscious mode: stops by itself after $(( limit / 60 )) minutes unplugged."
  echo "☕ Sleep fully disabled (lid-close too).$mode Press Ctrl-C to stop."
  {
    if (( power )); then
      # Watches the power source. It also keeps sudo's ticket fresh, so it can put sleep back
      # with nobody at the keyboard, and stops when this shell goes away.
      {
        local shell=$$ off= first=1 refreshed=$SECONDS src
        while kill -0 $shell 2>/dev/null; do
          if (( SECONDS - refreshed >= 60 )); then
            sudo -n -v 2>/dev/null
            refreshed=$SECONDS
          fi
          src=$(pmset -g batt 2>/dev/null)
          if [[ $src == *"drawing from '"* && $src != *"'AC Power'"* ]]; then  # battery or UPS
            if [[ -z $off ]]; then
              off=$SECONDS
              if (( first )); then
                echo "🔌 Not plugged in: stopping at $(date -v+${limit}S +%T) unless it's plugged in by then."
              else
                echo "🔌 $(date +%T) Unplugged: stopping at $(date -v+${limit}S +%T) unless it's plugged back in."
              fi
            elif (( SECONDS - off >= limit )); then
              echo "🔋 $(date +%T) Unplugged for $(( limit / 60 )) minutes: stopping."
              if sudo -n pmset -a disablesleep 0 2>/dev/null; then
                : > $restored
                echo "😴 Sleep re-enabled."
              else
                echo "😬 Couldn't re-enable sleep: sudo wants the password again. Run: sudo pmset -a disablesleep 0"
              fi
              # real-caffeinate -p [-t n]: caffeinate waits on this watcher (-w), so it exits by
              # itself when this loop ends. real-caffeinate -p <command>: -w doesn't apply; the
              # command took caffeinate's pid, and a forked caffeinate that ignores SIGINT holds
              # the assertions. Stop that one, and the command runs on.
              pkill -TERM -x -P "$(pgrep -d, -P $shell)" caffeinate
              break
            fi
          elif [[ -n $off ]]; then
            off=
            echo "🔌 $(date +%T) Plugged back in: staying awake."
          fi
          first=0
          sleep 5
        done
      } &!
      watcher=$!
      args=(-w $watcher "${args[@]}")
    fi
    caffeinate -ims "${args[@]}"
  } always {
    [[ -n $watcher ]] && kill $watcher 2>/dev/null
    if [[ -e $restored ]]; then
      rm -f $restored
    else
      sudo pmset -a disablesleep 0
      echo "😴 Sleep re-enabled."
    fi
  }
}
