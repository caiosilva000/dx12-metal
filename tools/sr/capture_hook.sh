# sourced by e33shot.sh after loading: turn and walk, a full screenshot after each settle
for i in $(seq ${N:-40}); do
  case $((i % 5)) in
    0) KS hold:w:$((800 + (i % 3) * 600)) wait:300 ;;
    1) KS mouse:400:0:40 ;;
    2) KS mouse:0:-120:20 ;;
    3) KS mouse:-700:60:50 ;;
    4) KS mouse:250:60:30 ;;
  esac
  sleep 2.5; watch
  touch $SP/$tag/shot; sleep 1.5
done
