// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
/**
 * The Java v1 client for socutil command sockets.
 *
 * <p>It is deliberately small and client-only: {@link hr.hrg.socutil.SocutilClient} connects to
 * one Unix-domain socket, encodes either an argv call or a named-params call, and decodes the
 * one-line `<exit> <errtext>` status. There is no runtime dependency, no HTTP server and no
 * command server.
 */
package hr.hrg.socutil;
