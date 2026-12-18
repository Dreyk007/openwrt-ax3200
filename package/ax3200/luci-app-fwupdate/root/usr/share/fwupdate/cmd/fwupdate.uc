#!/usr/bin/ucode
// Built-in command entry of the updater (luci-app-fwupdate); the launcher
// /usr/libexec/fwupdate and the updater package run this file. The command code is in
// fwupdate.cli_fwupdate.

'use strict';

import { main } from 'fwupdate.cli_fwupdate';

exit(main(ARGV));
