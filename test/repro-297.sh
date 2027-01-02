#!/bin/sh
zmx attach "repro-297-$$" sh -c '
    printf "Press Enter to print 300 lines and open less.\n"
    read -r reply
    awk "BEGIN { for (i = 1; i <= 300; i++) print i }"
    printf "In a fresh terminal, run: zmx attach %s\nThen press q there.\n" "$ZMX_SESSION" | LESS= less
    printf "Scroll up to find line 1. Press Enter to end the session.\n"
    read -r reply
'
