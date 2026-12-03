# Example of a macro written as a script, for boards the variables cannot describe.
# It is sourced by the shared library, so hid_sequence, sleep_ms, log_info and BOOT_MODE exist.
# Select it with BOOT_MACRO=example-script. Not tried on any machine here.
if [ "$BOOT_MODE" = Legacy ]; then
  hid_sequence wait:1500 F12x8 wait:3000 Down Enter
else
  hid_sequence wait:1500 F12x8 wait:3000 Enter
fi
