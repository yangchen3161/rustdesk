on run argv
  set skip_uid to ""
  if (count of argv) >= 1 then
    set skip_uid to item 1 of argv
  end if

  set sh1 to "launchctl bootout system/com.carriez.RustDesk_service 2>/dev/null || launchctl unload -w /Library/LaunchDaemons/com.carriez.RustDesk_service.plist 2>/dev/null || true;"
  set sh2 to "/bin/rm -f /Library/LaunchDaemons/com.carriez.RustDesk_service.plist;"
  set sh3 to "/bin/rm -f /Library/LaunchAgents/com.carriez.RustDesk_server.plist /Library/LaunchAgents/work.kapi.kapidesk.tray.plist;"
  set sh4 to "skip_uid=" & quoted form of skip_uid & "; uids=$(/usr/bin/who | /usr/bin/awk '{print $1}' | /usr/bin/sort -u | while read -r u; do [ -n \"$u\" ] && /usr/bin/id -u \"$u\" 2>/dev/null || true; done); console_u=$(/usr/bin/stat -f '%Su' /dev/console 2>/dev/null || true); if [ -n \"$console_u\" ] && [ \"$console_u\" != \"root\" ] && [ \"$console_u\" != \"loginwindow\" ]; then c_uid=$(/usr/bin/id -u \"$console_u\" 2>/dev/null || true); [ -n \"$c_uid\" ] && uids=\"$uids $c_uid\"; fi; for uid in $(printf '%s\\n' $uids | /usr/bin/sort -u); do case \"$uid\" in ''|0|*[!0-9]*) continue ;; esac; /bin/launchctl bootout gui/$uid/work.kapi.kapidesk.tray 2>/dev/null || /bin/launchctl asuser $uid /bin/launchctl remove work.kapi.kapidesk.tray 2>/dev/null || true; if [ -n \"$skip_uid\" ] && [ \"$uid\" = \"$skip_uid\" ]; then continue; fi; /bin/launchctl bootout gui/$uid/com.carriez.RustDesk_server 2>/dev/null || /bin/launchctl asuser $uid /bin/launchctl remove com.carriez.RustDesk_server 2>/dev/null || true; done;"

  set sh to sh1 & sh2 & sh3 & sh4
  do shell script sh with prompt "RustDesk wants to unload daemon" with administrator privileges
end run
