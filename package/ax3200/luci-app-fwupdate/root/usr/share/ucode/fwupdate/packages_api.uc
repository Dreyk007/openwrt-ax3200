// Plain-script view of fwupdate.packages for require(): onoff.uc loads it only when the build
// has *Keep my packages*, because without the feature packages.uc is absent. Reads nothing,
// writes nothing.

'use strict';

import { cancel } from 'fwupdate.packages';

return { cancel: cancel };
