#ifndef VPHONE_HV_UNIX_H
#define VPHONE_HV_UNIX_H

/*
 * Bind or connect an AF_UNIX stream socket to `path`. A path that does not
 * fit `sun_path` (104 bytes with its NUL) is reached through a symbolic link
 * to its folder, made in a private (0700) folder under /tmp and removed right
 * after the call. The kernel follows the link, so the socket bound or reached
 * is the one at `path`. A machine in a template build lives in
 * `.templates/.building-<key>-<uuid>/<key>/`, past the 104 bytes; without
 * this its VirtualUSB socket was never bound and DFU never came up, and its
 * vsock control socket was bound at a truncated path. The Swift side does the
 * same in `VPhoneUnixSocket.withAddressablePath`.
 *
 * Both return 0, or -1 with errno set.
 */
int vphone_hv_unix_bind(int fd, const char *path);
int vphone_hv_unix_connect(int fd, const char *path);

#endif /* VPHONE_HV_UNIX_H */
