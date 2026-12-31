/*
 * asr.c
 * Functions for handling asr connections
 *
 * Copyright (c) 2010-2012 Martin Szulecki. All Rights Reserved.
 * Copyright (c) 2012 Nikias Bassen. All Rights Reserved.
 * Copyright (c) 2010 Joshua Hill. All Rights Reserved.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301  USA
 */

#ifdef HAVE_CONFIG_H
#include <config.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <time.h>
#include <libimobiledevice/libimobiledevice.h>

#include <CommonCrypto/CommonDigest.h>
#include <limits.h>

#include "asr.h"
#include "idevicerestore.h"
#include "common.h"
#include "ipsw.h"
#include "vphone_restore_bridge.h"

#define ASR_VERSION 1
#define ASR_STREAM_ID 1
#define ASR_BUFFER_SIZE 65536
#define ASR_FEC_SLICE_STRIDE 40
#define ASR_PACKETS_PER_FEC 25
#define ASR_PAYLOAD_PACKET_SIZE 1450
#define ASR_PAYLOAD_CHUNK_SIZE 131072
#define ASR_CHECKSUM_CHUNK_SIZE 131072
/* How long a send may make no progress before it fails, in seconds. */
#define ASR_SEND_IDLE_SECONDS 60

int asr_open_with_timeout(idevice_t device, asr_client_t* asr, uint16_t port)
{
	int i = 0;
	int attempts = 1200;
	idevice_connection_t connection = NULL;
	idevice_error_t device_error = IDEVICE_E_SUCCESS;

	*asr = NULL;

	if (device == NULL) {
		return -1;
	}

	if (port == 0) {
		port = ASR_DEFAULT_PORT;
	}
	logger(LL_VERBOSE, "Connecting to ASR on port %u\n", port);

	for (i = 1; i <= attempts; i++) {
		device_error = idevice_connect(device, port, &connection);
		if (device_error == IDEVICE_E_SUCCESS) {
			break;
		}

		if (i >= attempts) {
			logger(LL_ERROR, "Unable to connect to ASR client\n");
			return -1;
		}

		usleep(50000);
		logger(LL_VERBOSE, "Retrying connection...\n");
	}

	asr_client_t asr_loc = (asr_client_t)malloc(sizeof(struct asr_client));
	memset(asr_loc, '\0', sizeof(struct asr_client));
	asr_loc->connection = connection;

	/* receive Initiate command message */
	plist_t data = NULL;
	asr_loc->checksum_chunks = 0;
	if (asr_receive(asr_loc, &data) < 0) {
		logger(LL_ERROR, "Unable to receive data from ASR\n");
		asr_free(asr_loc);
		plist_free(data);
		return -1;
	}
	plist_t node;
	node = plist_dict_get_item(data, "Command");
	if (node && (plist_get_node_type(node) == PLIST_STRING)) {
		char* strval = NULL;
		plist_get_string_val(node, &strval);
		if (strval && (strcmp(strval, "Initiate") != 0)) {
			logger(LL_ERROR, "Unexpected ASR plist received\n");
			logger_dump_plist(LL_VERBOSE, data, 1);
			plist_free(data);
			asr_free(asr_loc);
			return -1;
		}
	}

	node = plist_dict_get_item(data, "Checksum Chunks");
	if (node && (plist_get_node_type(node) == PLIST_BOOLEAN)) {
		plist_get_bool_val(node, &(asr_loc->checksum_chunks));
	}
	plist_free(data);

	*asr = asr_loc;

	return 0;
}

void asr_set_progress_callback(asr_client_t asr, asr_progress_cb_t cbfunc, void* userdata)
{
	if (!asr) {
		return;
	}
	asr->progress_cb = cbfunc;
	asr->progress_cb_data = userdata;
}

int asr_receive(asr_client_t asr, plist_t* data)
{
	uint32_t size = 0;
	char* buffer = NULL;
	plist_t request = NULL;
	idevice_error_t device_error = IDEVICE_E_SUCCESS;

	*data = NULL;

	buffer = (char*)malloc(ASR_BUFFER_SIZE);
	if (buffer == NULL) {
		logger(LL_ERROR, "Unable to allocate memory for ASR receive buffer\n");
		return -1;
	}

	device_error = idevice_connection_receive(asr->connection, buffer, ASR_BUFFER_SIZE, &size);
	if (device_error != IDEVICE_E_SUCCESS) {
		logger(LL_ERROR, "Unable to receive data from ASR\n");
		free(buffer);
		return -1;
	}
	plist_from_xml(buffer, size, &request);

	*data = request;

	logger(LL_DEBUG, "Received %d bytes:\n", size);
	logger_dump_plist(LL_DEBUG, request, 1);
	free(buffer);
	return 0;
}

int asr_send(asr_client_t asr, plist_t data)
{
	uint32_t size = 0;
	char* buffer = NULL;

	plist_to_xml(data, &buffer, &size);
	if (asr_send_buffer(asr, buffer, size) < 0) {
		logger(LL_ERROR, "Unable to send plist to ASR\n");
		free(buffer);
		return -1;
	}

	if (buffer)
		free(buffer);
	return 0;
}

/* Wait up to 100 ms for the connection to take more data.
 * Returns 0 if the socket is still alive (or fd is unavailable), or -1 if
 * poll or SO_ERROR reports a peer disconnect or socket error. */
static int asr_wait_writable(asr_client_t asr, short* out_revents, int* out_so_err)
{
	if (out_revents) {
		*out_revents = 0;
	}
	if (out_so_err) {
		*out_so_err = 0;
	}

	int fd = -1;
	if (idevice_connection_get_fd(asr->connection, &fd) != IDEVICE_E_SUCCESS || fd < 0) {
		usleep(100000);
		return 0;
	}

	struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
	int pret = poll(&pfd, 1, 100);
	if (pret < 0) {
		if (errno == EINTR || errno == EAGAIN) {
			return 0;
		}
		if (out_so_err) {
			*out_so_err = errno;
		}
		return -1;
	}

	int so_err = 0;
	socklen_t so_len = sizeof(so_err);
	if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) != 0) {
		so_err = 0;
	}

	if (out_revents) {
		*out_revents = pfd.revents;
	}
	if (out_so_err) {
		*out_so_err = so_err;
	}

	if ((pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) || so_err != 0) {
		return -1;
	}

	return 0;
}

int asr_send_buffer(asr_client_t asr, const void* data, size_t size)
{
	const char* next = data;
	size_t left = size;
	uint64_t idle_since = 0;
	idevice_error_t device_error = IDEVICE_E_SUCCESS;

	/* The socket takes less than all of it while the guest is slow to read,
	 * as when its ASR starts restoring the image. Send the rest instead of
	 * failing: a caller that sends the chunk again, or the next one, has
	 * corrupted the stream, and the guest closes the connection. */
	while (left > 0) {
		uint32_t bytes = 0;
		device_error = idevice_connection_send(asr->connection, next, (uint32_t)left, &bytes);
		next += bytes;
		left -= bytes;
		if (left == 0) {
			break;
		}
		if (bytes > 0) {
			idle_since = 0;
			continue;
		}
		/* By the clock: a send that takes nothing can itself block for
		 * seconds, so counting attempts would wait far longer. */
		uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
		if (idle_since == 0) {
			idle_since = now;
		} else if (now - idle_since > (uint64_t)ASR_SEND_IDLE_SECONDS * 1000000000ULL) {
			logger(LL_ERROR, "Unable to send data to ASR (backpressure stall timed out after %ds, ETIMEDOUT). Sent %zu of %zu bytes (error %d).\n",
			       ASR_SEND_IDLE_SECONDS, size - left, size, device_error);
			return -1;
		}
		short revents = 0;
		int so_err = 0;
		if (asr_wait_writable(asr, &revents, &so_err) < 0) {
			static const struct { short mask; const char* name; } flag_names[] = {
				{ POLLOUT, "POLLOUT" },
				{ POLLHUP, "POLLHUP" },
				{ POLLERR, "POLLERR" },
				{ POLLNVAL, "POLLNVAL" },
			};
			char flags[48] = "";
			size_t pos = 0;
			for (size_t i = 0; i < sizeof(flag_names) / sizeof(flag_names[0]); i++) {
				if (revents & flag_names[i].mask) {
					int n = snprintf(flags + pos, sizeof(flags) - pos, "%s%s", pos ? "|" : "", flag_names[i].name);
					if (n > 0 && (size_t)n < sizeof(flags) - pos) {
						pos += (size_t)n;
					}
				}
			}
			logger(LL_ERROR, "Unable to send data to ASR (peer disconnected or socket error: revents=0x%x [%s], so_err=%d [%s]). Sent %zu of %zu bytes (error %d).\n",
			       (unsigned int)(unsigned short)revents,
			       flags[0] ? flags : "none",
			       so_err,
			       so_err ? strerror(so_err) : "none",
			       size - left, size, device_error);
			return -1;
		}
	}

	return 0;
}

void asr_free(asr_client_t asr)
{
	if (asr != NULL) {
		if (asr->connection != NULL) {
			idevice_disconnect(asr->connection);
			asr->connection = NULL;
		}
		free(asr);
		asr = NULL;
	}
}

int asr_send_validation_packet_info(asr_client_t asr, uint64_t ipsw_size)
{
	plist_t payload_info = plist_new_dict();
	plist_dict_set_item(payload_info, "Port", plist_new_uint(1));
	plist_dict_set_item(payload_info, "Size", plist_new_uint(ipsw_size));

	plist_t packet_info = plist_new_dict();
	if (asr->checksum_chunks) {
		plist_dict_set_item(packet_info, "Checksum Chunk Size", plist_new_uint(ASR_CHECKSUM_CHUNK_SIZE));
	}
	plist_dict_set_item(packet_info, "FEC Slice Stride", plist_new_uint(ASR_FEC_SLICE_STRIDE));
	plist_dict_set_item(packet_info, "Packet Payload Size", plist_new_uint(ASR_PAYLOAD_PACKET_SIZE));
	plist_dict_set_item(packet_info, "Packets Per FEC", plist_new_uint(ASR_PACKETS_PER_FEC));
	plist_dict_set_item(packet_info, "Payload", payload_info);
	plist_dict_set_item(packet_info, "Stream ID", plist_new_uint(ASR_STREAM_ID));
	plist_dict_set_item(packet_info, "Version", plist_new_uint(ASR_VERSION));

	if (asr_send(asr, packet_info)) {
		plist_free(packet_info);
		return -1;
	}
	plist_free(packet_info);

	return 0;
}

int asr_perform_validation(asr_client_t asr, ipsw_file_handle_t file)
{
	uint64_t length = 0;
	char* command = NULL;
	plist_t node = NULL;
	plist_t packet = NULL;
	int attempts = 0;

	length = ipsw_file_size(file);

	// Expected by device after every initiate
	if (asr_send_validation_packet_info(asr, length) < 0) {
		logger(LL_ERROR, "Unable to send validation packet info to ASR\n");
		return -1;
	}

	while (1) {
		if (asr_receive(asr, &packet) < 0) {
			logger(LL_ERROR, "Unable to receive validation packet\n");
			return -1;
		}

		if (packet == NULL) {
			if (attempts < 10) {
				logger(LL_INFO, "Retrying to receive validation packet... %d\n", attempts);
				attempts++;
				sleep(1);
				continue;
			}
		}

		attempts = 0;

		node = plist_dict_get_item(packet, "Command");
		if (!node || plist_get_node_type(node) != PLIST_STRING) {
			logger(LL_ERROR, "Unable to find command node in validation request\n");
			return -1;
		}
		plist_get_string_val(node, &command);

		// Added for iBridgeOS 9.0 - second initiate request to change to checksum chunks
		if (!strcmp(command, "Initiate")) {
			// This might switch on the second Initiate
			node = plist_dict_get_item(packet, "Checksum Chunks");
			if (node && (plist_get_node_type(node) == PLIST_BOOLEAN)) {
				plist_get_bool_val(node, &(asr->checksum_chunks));
			}
			plist_free(packet);

			// Expected by device after every Initiate
			if (asr_send_validation_packet_info(asr, length) < 0) {
				logger(LL_ERROR, "Unable to send validation packet info to ASR\n");
				return -1;
			}

			// A OOBData request should follow
			continue;
		}

		if (!strcmp(command, "OOBData")) {
			int ret = asr_handle_oob_data_request(asr, packet, file);
			plist_free(packet);
			if (ret < 0)
				return ret;
		} else if(!strcmp(command, "Payload")) {
			plist_free(packet);
			break;

		} else {
			logger(LL_ERROR, "Unknown command received from ASR\n");
			plist_free(packet);
			return -1;
		}
	}

	return 0;
}

int asr_handle_oob_data_request(asr_client_t asr, plist_t packet, ipsw_file_handle_t file)
{
	char* oob_data = NULL;
	uint64_t oob_offset = 0;
	uint64_t oob_length = 0;
	plist_t oob_length_node = NULL;
	plist_t oob_offset_node = NULL;

	oob_length_node = plist_dict_get_item(packet, "OOB Length");
	if (!oob_length_node || PLIST_UINT != plist_get_node_type(oob_length_node)) {
		logger(LL_ERROR, "Unable to find OOB data length\n");
		return -1;
	}
	plist_get_uint_val(oob_length_node, &oob_length);

	oob_offset_node = plist_dict_get_item(packet, "OOB Offset");
	if (!oob_offset_node || PLIST_UINT != plist_get_node_type(oob_offset_node)) {
		logger(LL_ERROR, "Unable to find OOB data offset\n");
		return -1;
	}
	plist_get_uint_val(oob_offset_node, &oob_offset);

	oob_data = (char*) malloc(oob_length);
	if (oob_data == NULL) {
		logger(LL_ERROR, "Out of memory\n");
		return -1;
	}

	if (ipsw_file_seek(file, oob_offset, SEEK_SET) < 0) {
		logger(LL_ERROR, "Unable to seek to OOB offset 0x%" PRIx64 "\n", oob_offset);
		free(oob_data);
		return -1;
	}
	int64_t ir = ipsw_file_read(file, oob_data, oob_length);
	if (ir != oob_length) {
		logger(LL_ERROR, "Unable to read OOB data from filesystem offset 0x%" PRIx64 ", oob_length %" PRIu64 ", read returned %" PRIi64"\n", oob_offset, oob_length, ir);
		free(oob_data);
		return -1;
	}

	if (asr_send_buffer(asr, oob_data, oob_length) < 0) {
		logger(LL_ERROR, "Unable to send OOB data to ASR\n");
		free(oob_data);
		return -1;
	}
	free(oob_data);
	return 0;
}

void vphone_restore_asr_sha1(const void *data, size_t size,
    uint8_t digest[VPHONE_ASR_SHA1_DIGEST_SIZE])
{
	/* ASR chunk checksums are SHA-1 by protocol; CommonCrypto dispatches to
	 * ARMv8 SHA-1 hardware instructions on Apple Silicon instead of a scalar loop. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	if (size <= (size_t)UINT32_MAX) {
		CC_SHA1(data, (CC_LONG)size, digest);
		return;
	}
	CC_SHA1_CTX ctx;
	CC_SHA1_Init(&ctx);
	const uint8_t *cursor = (const uint8_t *)data;
	size_t remaining = size;
	while (remaining > 0) {
		CC_LONG step = remaining > (size_t)UINT32_MAX ? UINT32_MAX : (CC_LONG)remaining;
		CC_SHA1_Update(&ctx, cursor, step);
		cursor += step;
		remaining -= step;
	}
	CC_SHA1_Final(digest, &ctx);
#pragma clang diagnostic pop
}

#define ASR_RING_SLOTS 8

typedef struct {
	char* data;
	uint32_t payload_size;
	uint32_t send_size;
} asr_ring_slot_t;

typedef struct {
	ipsw_file_handle_t file;
	uint64_t length;
	uint8_t checksum_chunks;

	asr_ring_slot_t slots[ASR_RING_SLOTS];
	int head;
	int tail;
	int count;
	int done;
	int read_error;
	int abort;

	pthread_mutex_t lock;
	pthread_cond_t not_empty;
	pthread_cond_t not_full;
} asr_pipeline_t;

static void* asr_producer_main(void* arg)
{
	asr_pipeline_t* p = (asr_pipeline_t*)arg;
	uint64_t remaining = p->length;
	int retry = 10;

	while (remaining > 0 && retry >= 0) {
		pthread_mutex_lock(&p->lock);
		while (p->count == ASR_RING_SLOTS && !p->abort) {
			pthread_cond_wait(&p->not_full, &p->lock);
		}
		if (p->abort) {
			pthread_mutex_unlock(&p->lock);
			return NULL;
		}
		int idx = p->tail;
		pthread_mutex_unlock(&p->lock);

		uint32_t size = ASR_PAYLOAD_CHUNK_SIZE;
		if (remaining < ASR_PAYLOAD_CHUNK_SIZE) {
			size = (uint32_t)remaining;
		}
		char* buf = p->slots[idx].data;
		if (ipsw_file_read(p->file, buf, size) != (int64_t)size) {
			logger(LL_ERROR, "Error reading filesystem\n");
			retry--;
			ipsw_file_seek(p->file, (int64_t)(p->length - remaining), SEEK_SET);
			continue;
		}

		uint32_t sendsize = size;
		if (p->checksum_chunks) {
			vphone_restore_asr_sha1(buf, size, (uint8_t*)(buf + size));
			sendsize += 20;
		}
		p->slots[idx].payload_size = size;
		p->slots[idx].send_size = sendsize;
		remaining -= size;

		pthread_mutex_lock(&p->lock);
		p->tail = (p->tail + 1) % ASR_RING_SLOTS;
		p->count++;
		pthread_cond_signal(&p->not_empty);
		pthread_mutex_unlock(&p->lock);
	}

	pthread_mutex_lock(&p->lock);
	if (remaining > 0) {
		p->read_error = 1;
	}
	p->done = 1;
	pthread_cond_signal(&p->not_empty);
	pthread_mutex_unlock(&p->lock);
	return NULL;
}

int asr_send_payload(asr_client_t asr, ipsw_file_handle_t file)
{
	uint64_t length = ipsw_file_size(file);
	uint64_t bytes = 0;
	double progress = 0;

	ipsw_file_seek(file, 0, SEEK_SET);

	int fd = -1;
	if (idevice_connection_get_fd(asr->connection, &fd) == IDEVICE_E_SUCCESS && fd >= 0) {
		int sndbuf = 2 * 1024 * 1024;
		(void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
	}

	asr_pipeline_t pipe;
	memset(&pipe, 0, sizeof(pipe));
	pipe.file = file;
	pipe.length = length;
	pipe.checksum_chunks = asr->checksum_chunks;

	size_t slot_stride = (size_t)ASR_PAYLOAD_CHUNK_SIZE + 20U;
	char* slab = (char*)malloc(slot_stride * ASR_RING_SLOTS);
	if (slab == NULL) {
		logger(LL_ERROR, "Out of memory allocating ASR pipeline buffer\n");
		return -1;
	}
	for (int s = 0; s < ASR_RING_SLOTS; s++) {
		pipe.slots[s].data = slab + (size_t)s * slot_stride;
	}

	pthread_mutex_init(&pipe.lock, NULL);
	pthread_cond_init(&pipe.not_empty, NULL);
	pthread_cond_init(&pipe.not_full, NULL);

	pthread_t producer;
	int created = (pthread_create(&producer, NULL, asr_producer_main, &pipe) == 0);
	int send_failed = 0;

	if (!created) {
		/* Fallback to synchronous single-buffer send if thread creation fails. */
		char* data = slab;
		uint64_t i = length;
		int retry = 10;
		while (i > 0 && retry >= 0) {
			uint32_t size = (i < ASR_PAYLOAD_CHUNK_SIZE) ? (uint32_t)i : ASR_PAYLOAD_CHUNK_SIZE;
			if (ipsw_file_read(file, data, size) != (int64_t)size) {
				logger(LL_ERROR, "Error reading filesystem\n");
				retry--;
				ipsw_file_seek(file, (int64_t)(length - i), SEEK_SET);
				continue;
			}
			uint32_t sendsize = size;
			if (asr->checksum_chunks) {
				vphone_restore_asr_sha1(data, size, (uint8_t*)(data + size));
				sendsize += 20;
			}
			if (asr_send_buffer(asr, data, sendsize) < 0) {
				logger(LL_ERROR, "Unable to send filesystem payload chunk\n");
				send_failed = 1;
				break;
			}
			bytes += size;
			progress = ((double)bytes / (double)length);
			if (asr->progress_cb && ((int)(progress * 100) > asr->lastprogress)) {
				asr->progress_cb(progress, asr->progress_cb_data);
				asr->lastprogress = (int)(progress * 100);
			}
			i -= size;
		}
		pthread_cond_destroy(&pipe.not_full);
		pthread_cond_destroy(&pipe.not_empty);
		pthread_mutex_destroy(&pipe.lock);
		free(slab);
		return (!send_failed && i == 0) ? 0 : -1;
	}

	while (1) {
		pthread_mutex_lock(&pipe.lock);
		while (pipe.count == 0 && !pipe.done) {
			pthread_cond_wait(&pipe.not_empty, &pipe.lock);
		}
		if (pipe.count == 0 && pipe.done) {
			pthread_mutex_unlock(&pipe.lock);
			break;
		}
		int idx = pipe.head;
		uint32_t payload_size = pipe.slots[idx].payload_size;
		uint32_t send_size = pipe.slots[idx].send_size;
		const char* buf = pipe.slots[idx].data;
		pthread_mutex_unlock(&pipe.lock);

		if (asr_send_buffer(asr, buf, send_size) < 0) {
			logger(LL_ERROR, "Unable to send filesystem payload chunk\n");
			send_failed = 1;
			pthread_mutex_lock(&pipe.lock);
			pipe.abort = 1;
			pthread_cond_signal(&pipe.not_full);
			pthread_mutex_unlock(&pipe.lock);
			break;
		}

		pthread_mutex_lock(&pipe.lock);
		pipe.head = (pipe.head + 1) % ASR_RING_SLOTS;
		pipe.count--;
		pthread_cond_signal(&pipe.not_full);
		pthread_mutex_unlock(&pipe.lock);

		bytes += payload_size;
		progress = ((double)bytes / (double)length);
		if (asr->progress_cb && ((int)(progress * 100) > asr->lastprogress)) {
			asr->progress_cb(progress, asr->progress_cb_data);
			asr->lastprogress = (int)(progress * 100);
		}
	}

	pthread_join(producer, NULL);
	int ok = (!send_failed && !pipe.read_error && bytes == length);

	pthread_cond_destroy(&pipe.not_full);
	pthread_cond_destroy(&pipe.not_empty);
	pthread_mutex_destroy(&pipe.lock);
	free(slab);
	return ok ? 0 : -1;
}
