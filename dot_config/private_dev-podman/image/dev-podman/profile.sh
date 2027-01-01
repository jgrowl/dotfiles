# dev-podman: environment for every login shell in the development container.
# Installed as /etc/profile.d/zz-dev-podman.sh and read by any POSIX shell
# (dash for `sh -lc`, as Trunk hooks use; bash -l). Keep it POSIX: no
# arrays, [[ ]], `source`, `local`, or Bash completion. Interactive Bash
# setup lives in /opt/dev-podman/bashrc.
#
# Debian's /etc/profile replaces PATH, which drops the image's tool
# directories (Node, Cargo, Trunk, wasm-bindgen). The image build substitutes
# its own PATH for @IMAGE_PATH@ below; this file puts it back, after the
# user's Cargo and local bin directories, without duplicates.

CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
export CARGO_HOME

_devpod_all="$CARGO_HOME/bin:$HOME/.local/bin:@IMAGE_PATH@:$PATH"
_devpod_new=
_devpod_ifs=$IFS
IFS=:
for _devpod_d in $_devpod_all; do
  [ -n "$_devpod_d" ] || continue
  case ":$_devpod_new:" in
    *":$_devpod_d:"*) ;;
    *) _devpod_new="${_devpod_new:+$_devpod_new:}$_devpod_d" ;;
  esac
done
IFS=$_devpod_ifs
PATH=$_devpod_new
export PATH
unset _devpod_all _devpod_new _devpod_ifs _devpod_d
