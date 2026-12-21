on run argv
  set daemon_file to item 1 of argv
  set agent_file to item 2 of argv
  set user to item 3 of argv
  set tray_file to ""
  if (count of argv) >= 4 then
    set tray_file to item 4 of argv
  end if

  set prefs_dir to "/Users/" & user & "/Library/Preferences/com.carriez.RustDesk/"
  set root_prefs_dir to "/var/root/Library/Preferences/com.carriez.RustDesk"
  set prefs_toml to quoted form of (prefs_dir & "RustDesk.toml")
  set prefs2_toml to quoted form of (prefs_dir & "RustDesk2.toml")
  set root_prefs_q to quoted form of root_prefs_dir
  set root_prefs_slash_q to quoted form of (root_prefs_dir & "/")

  set sh1 to "printf '%s\\n' " & quoted form of daemon_file & " > /Library/LaunchDaemons/com.carriez.RustDesk_service.plist && chmod 644 /Library/LaunchDaemons/com.carriez.RustDesk_service.plist && chown root:wheel /Library/LaunchDaemons/com.carriez.RustDesk_service.plist;"

  set sh2 to "printf '%s\\n' " & quoted form of agent_file & " > /Library/LaunchAgents/com.carriez.RustDesk_server.plist && chmod 644 /Library/LaunchAgents/com.carriez.RustDesk_server.plist && chown root:wheel /Library/LaunchAgents/com.carriez.RustDesk_server.plist;"

  set sh2b to ""
  if tray_file is not "" then
    set sh2b to "printf '%s\\n' " & quoted form of tray_file & " > /Library/LaunchAgents/work.kapi.kapidesk.tray.plist && chmod 644 /Library/LaunchAgents/work.kapi.kapidesk.tray.plist && chown root:wheel /Library/LaunchAgents/work.kapi.kapidesk.tray.plist;"
  end if

  set sh3 to "mkdir -p " & root_prefs_q & "; if [ -f " & prefs_toml & " ]; then cp -f " & prefs_toml & " " & root_prefs_slash_q & "; fi;"

  set sh4 to "if [ -f " & prefs2_toml & " ]; then cp -f " & prefs2_toml & " " & root_prefs_slash_q & "; fi;"

  set sh5 to "launchctl bootout system/com.carriez.RustDesk_service 2>/dev/null || launchctl unload -w /Library/LaunchDaemons/com.carriez.RustDesk_service.plist 2>/dev/null || true; i=0; while [ $i -lt 10 ] && launchctl print system/com.carriez.RustDesk_service >/dev/null 2>&1; do /bin/sleep 0.2; i=$((i + 1)); done; launchctl enable system/com.carriez.RustDesk_service 2>/dev/null || true; launchctl enable user/0/com.carriez.RustDesk_server 2>/dev/null || true; launchctl enable system/com.carriez.RustDesk_server 2>/dev/null || true; uid=$(id -u " & quoted form of user & " 2>/dev/null || true); if [ -n \"$uid\" ]; then launchctl enable gui/$uid/com.carriez.RustDesk_server 2>/dev/null || true; launchctl enable gui/$uid/work.kapi.kapidesk.tray 2>/dev/null || true; fi; launchctl bootstrap system /Library/LaunchDaemons/com.carriez.RustDesk_service.plist 2>/dev/null || ( /bin/sleep 0.5 && launchctl bootstrap system /Library/LaunchDaemons/com.carriez.RustDesk_service.plist 2>/dev/null ) || launchctl load -w /Library/LaunchDaemons/com.carriez.RustDesk_service.plist;"

  set sh to sh1 & sh2 & sh2b & sh3 & sh4 & sh5

  do shell script sh with prompt "RustDesk wants to install daemon and agent" with administrator privileges
end run
