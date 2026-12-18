#!/usr/bin/ucode
// Built-in command entry of *Keep my packages* (luci-app-fwupdate); the launcher
// /usr/libexec/fwupdate-packages and the updater package run this file. The command code is
// in fwupdate.cli_packages.

'use strict';

import { main } from 'fwupdate.cli_packages';

exit(main(ARGV));
