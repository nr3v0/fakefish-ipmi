#!/bin/bash
# Prints On or Off for the real chassis state. Non-zero exit if the BMC can't be queried.
. "$(dirname "$0")/common.sh"
power_status
