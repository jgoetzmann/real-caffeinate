# real-caffeinate: blocks all sleep (including lid close) until Ctrl-C
real-caffeinate() {
  sudo pmset -a disablesleep 1 || return 1
  echo "☕ Sleep fully disabled (lid-close too). Press Ctrl-C to stop."
  {
    caffeinate -dimsu "$@"
  } always {
    sudo pmset -a disablesleep 0
    echo "😴 Sleep re-enabled."
  }
}
