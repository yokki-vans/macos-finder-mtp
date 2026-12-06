"""Expose the selected USB device through a loopback-only, authenticated WebDAV mount."""
import errno
import json
import os
from pathlib import Path
import pty
import re
import secrets
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata

sys.path.insert(0, str(Path(__file__).with_name("Python")))
from cheroot.wsgi import Server
from wsgidav.dav_error import DAVError
from wsgidav.dav_provider import DAVCollection, DAVNonCollection, DAVProvider
from wsgidav.wsgidav_app import WsgiDAVApp


class BridgeError(Exception):
    def __init__(self, reply):
        self.code = reply.get("code", errno.EIO)
        super().__init__(reply.get("error", "MTP connection closed"))


class Bridge:
    def __init__(self, executable, selector, scratch):
        self.process = subprocess.Popen(
            [executable, selector], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        )
        self.scratch = scratch
        self.lock = threading.RLock()
        try:
            self.name = self.receive()
        except Exception:
            self.close()
            raise

    def receive(self):
        line = self.process.stdout.readline()
        if not line:
            raise BridgeError({"code": errno.ENODEV, "error": "The MTP device disconnected."})
        response = json.loads(line)
        if "error" in response:
            raise BridgeError(response)
        return response["result"]

    def request(self, operation, **arguments):
        with self.lock:
            try:
                self.process.stdin.write(json.dumps(dict(operation=operation, **arguments)) + "\n")
                self.process.stdin.flush()
                return self.receive()
            except BrokenPipeError as error:
                raise DAVError(503, "The MTP device disconnected.") from error
            except BridgeError as error:
                status = {
                    errno.ENOSPC: 507, errno.EROFS: 403, errno.EACCES: 403,
                    errno.ENODEV: 503, errno.ENOENT: 404, errno.ENOTSUP: 501,
                    errno.EEXIST: 409, errno.EBUSY: 423,
                }.get(error.code, 502)
                raise DAVError(status, str(error)) from error

    def temporary_file(self):
        return tempfile.NamedTemporaryFile(dir=self.scratch, delete=False)

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()


def normalized(name):
    return unicodedata.normalize("NFC", name)


def valid_name(name):
    if (not name or name in (".", "..") or "/" in name or "\0" in name
            or len(name.encode("utf-8")) > 255):
        raise DAVError(400, "Invalid file name.")
    return normalized(name)


def projected(entries):
    result = {}
    for entry in sorted(entries, key=lambda item: item["id"]):
        name = normalized(entry["name"].replace("/", "∕"))
        if not name or name in (".", "..") or any(ord(char) < 32 for char in name):
            name = f'MTP {entry["id"]}'
        if name in result:
            name += f' [{entry["id"]}]'
        while name in result:
            name += "_"
        result[name] = entry
    return result


class Provider(DAVProvider):
    def __init__(self, bridge):
        super().__init__()
        self.bridge = bridge
        self.areas = projected(bridge.request("areas"))
        if not self.areas:
            raise BridgeError({"code": errno.ENODEV, "error": "No storages are available."})
        self.cache = {}

    def children(self, storage, folder):
        key = (storage, folder)
        with self.bridge.lock:
            now = time.monotonic()
            expires, entries = self.cache.get(key, (0, {}))
            if expires <= now:
                entries = projected(self.bridge.request("children", storage=storage, parent=folder))
                if len(self.cache) >= 256:
                    self.cache.clear()
                self.cache[key] = (time.monotonic() + 1.5, entries)
            return entries

    def invalidate(self):
        self.cache.clear()

    def get_resource_inst(self, path, environ):
        parts = [normalized(part) for part in path.strip("/").split("/") if part]
        if not parts:
            return Folder("/", environ, None, None, None)
        area = self.areas.get(parts[0])
        if area is None:
            return None
        entry = None
        parent = None
        for index, name in enumerate(parts[1:], 1):
            entry = self.children(area["id"], parent).get(name)
            if entry is None:
                return None
            if index == len(parts) - 1:
                break
            if not entry["directory"]:
                return None
            parent = entry["id"]
        cls = File if entry and not entry["directory"] else Folder
        return cls("/" + "/".join(parts), environ, area, entry, parent)


class Resource:
    def initialize(self, area, entry, parent):
        self.area, self.entry, self.parent = area, entry, parent
        self.bridge = self.provider.bridge

    @property
    def object_id(self):
        return self.entry["id"] if self.entry else None

    def get_last_modified(self):
        return (self.entry or {}).get("modified") or 0

    def writable(self):
        if not self.area or not self.area["writable"]:
            raise DAVError(403, "This storage is read only.")

    def handle_delete(self):
        self.writable()
        if self.object_id is None:
            raise DAVError(403, "A storage cannot be removed.")
        return False

    def delete(self):
        self.handle_delete()
        with self.bridge.lock:
            if self.is_collection:
                self.provider.invalidate()
            if self.is_collection and self.get_member_names():
                raise DAVError(409, "The folder is not empty.")
            self.bridge.request("delete", object=self.object_id)
            self.provider.invalidate()
            self.remove_all_properties(recursive=False)
            self.remove_all_locks(recursive=False)

    def handle_move(self, dest_path):
        self.writable()
        if self.object_id is None:
            raise DAVError(403, "A storage cannot be moved.")
        directory, name = dest_path.rstrip("/").rsplit("/", 1)
        name = valid_name(name)
        with self.bridge.lock:
            dest = self.provider.get_resource_inst(directory, self.environ)
            dest.writable()
            if dest.area["id"] != self.area["id"]:
                raise DAVError(409, "Copy between storages, then delete the original.")
            target = self.provider.get_resource_inst(dest_path, self.environ)
            if target and target.object_id == self.object_id:
                return True
            if target and (target.is_collection or self.is_collection):
                raise DAVError(409, "The destination folder already exists.")
            backup = secrets.token_hex(12)
            if target:
                self.bridge.request("rename", object=target.object_id, name=f"MTP-recovery-{backup}")
            original = self.path.rsplit("/", 1)[-1]
            moving = self.parent != dest.object_id
            moved = False
            renamed = False
            try:
                if moving and original != name:
                    self.bridge.request("rename", object=self.object_id, name=f"MTP-recovery-{secrets.token_hex(12)}")
                    renamed = True
                if moving:
                    self.bridge.request("move", object=self.object_id, storage=self.area["id"], parent=dest.object_id)
                    moved = True
                if original != name:
                    self.bridge.request("rename", object=self.object_id, name=name)
            except DAVError:
                if moved:
                    self.recover("move", object=self.object_id, storage=self.area["id"], parent=self.parent)
                if renamed:
                    self.recover("rename", object=self.object_id, name=original)
                if target:
                    self.recover("rename", object=target.object_id, name=name)
                raise
            else:
                if target:
                    self.recover("delete", object=target.object_id)
                self.remove_all_locks(recursive=True)
            finally:
                self.provider.invalidate()
        return True

    def recover(self, operation, **arguments):
        try:
            self.bridge.request(operation, **arguments)
        except DAVError as error:
            print(f"MTP recovery: {error}", file=sys.stderr)


class Folder(Resource, DAVCollection):
    def __init__(self, path, environ, area, entry, parent):
        super().__init__(path, environ)
        self.initialize(area, entry, parent)

    def get_member_names(self):
        if self.area is None:
            return list(self.provider.areas)
        return list(self.provider.children(self.area["id"], self.object_id))

    def get_available_bytes(self):
        return self.area["free"] if self.area else sum(area["free"] for area in self.provider.areas.values())

    def get_used_bytes(self):
        areas = [self.area] if self.area else self.provider.areas.values()
        return sum(max(area["capacity"] - area["free"], 0) for area in areas)

    def create_collection(self, name):
        self.writable()
        name = valid_name(name)
        with self.bridge.lock:
            if name in self.get_member_names():
                raise DAVError(409, "The name already exists.")
            self.bridge.request("mkdir", name=name, storage=self.area["id"], parent=self.object_id)
            self.provider.invalidate()

    def create_empty_resource(self, name):
        self.writable()
        name = valid_name(name)
        file = File(f"{self.path.rstrip('/')}/{name}", self.environ, self.area, None, self.object_id)
        if self.environ["REQUEST_METHOD"] == "LOCK":
            file.begin_write().close()
            file.end_write(with_errors=False)
        return file

    def support_recursive_delete(self):
        return False

    def handle_copy(self, dest_path, *, depth_infinity):
        if self.provider.get_resource_inst(dest_path, self.environ):
            raise DAVError(409, "Choose a new name for the copied folder.")
        return False

    def copy_move_single(self, dest_path, *, is_move):
        if is_move:
            raise DAVError(501)
        directory, name = dest_path.rstrip("/").rsplit("/", 1)
        target = self.provider.get_resource_inst(dest_path, self.environ)
        if target:
            target.writable()
        else:
            self.provider.get_resource_inst(directory, self.environ).create_collection(name)


class File(Resource, DAVNonCollection):
    def __init__(self, path, environ, area, entry, parent):
        super().__init__(path, environ)
        self.initialize(area, entry, parent)
        self.staging = None

    def get_content_length(self):
        return self.entry["size"] if self.entry else 0

    def get_etag(self):
        return f'{self.object_id}-{self.get_content_length()}-{self.get_last_modified()}'

    def support_etag(self):
        return True

    def support_ranges(self):
        return True

    def get_content(self):
        temporary = self.bridge.temporary_file()
        filename = temporary.name
        temporary.close()
        try:
            self.bridge.request("download", object=self.object_id, file=filename)
            return open(filename, "rb")
        finally:
            os.unlink(filename)

    def begin_write(self, *, content_type=None):
        self.writable()
        self.staging = self.bridge.temporary_file()
        return self.staging

    def end_write(self, *, with_errors):
        if self.staging is None:
            return
        path = self.staging.name
        self.staging.close()
        try:
            if not with_errors:
                self.commit(path)
        finally:
            os.unlink(path)
            self.staging = None

    def commit(self, path):
        with self.bridge.lock:
            name = self.path.rsplit("/", 1)[-1]
            self.provider.invalidate()
            current = self.provider.get_resource_inst(self.path, self.environ)
            if current and (current.is_collection or current.object_id != self.object_id):
                raise DAVError(409, "The destination changed during the transfer.")
            if current is None and self.object_id is not None:
                raise DAVError(409, "The destination disappeared during the transfer.")
            size = os.path.getsize(path)
            object_id = self.bridge.request("upload", storage=self.area["id"], parent=self.parent,
                                            object=self.object_id, name=name, file=path, size=size)
            self.entry = dict(id=object_id, size=size, modified=int(time.time()), directory=False)
            self.provider.invalidate()

    def handle_copy(self, dest_path, *, depth_infinity):
        self.copy_move_single(dest_path, is_move=False)
        return True

    def copy_move_single(self, dest_path, *, is_move):
        if is_move:
            raise DAVError(501)
        with self.bridge.lock:
            directory, name = dest_path.rsplit("/", 1)
            parent = self.provider.get_resource_inst(directory, self.environ)
            target = self.provider.get_resource_inst(dest_path, self.environ) or parent.create_empty_resource(name)
            if target.is_collection:
                raise DAVError(409, "The destination is a folder.")
            temp = self.bridge.temporary_file()
            temp.close()
            try:
                self.bridge.request("download", object=self.object_id, file=temp.name)
                target.writable()
                target.commit(temp.name)
            finally:
                os.unlink(temp.name)


def mount(address, location, name, password):
    # -i reads credentials from a private terminal. They stay out of arguments and the mount table.
    pid, terminal = pty.fork()
    if pid == 0:
        os.execv("/sbin/mount_webdav", ["mount_webdav", "-i", "-S", "-s", "-v", name, address, location])
    status = None
    deadline = time.monotonic() + 25
    output = b""
    submitted = 0
    try:
        while time.monotonic() < deadline:
            readable, _, _ = select.select([terminal], [], [], 0.25)
            if readable:
                try:
                    chunk = os.read(terminal, 8192)
                except OSError as error:
                    if error.errno != errno.EIO:
                        raise
                    break
                output += chunk
                if submitted == 0 and re.search(rb"user\s*name[^\r\n]*:", output, re.I):
                    os.write(terminal, b"mtp\n")
                    submitted = 1
                if submitted == 1 and re.search(rb"password[^\r\n]*:", output, re.I):
                    os.write(terminal, password.encode("ascii") + b"\n")
                    submitted = 2
            done, result = os.waitpid(pid, os.WNOHANG)
            if done:
                status = result
                break
        if status is None:
            if time.monotonic() >= deadline:
                os.kill(pid, signal.SIGTERM)
            _, status = os.waitpid(pid, 0)
        if status != 0 or not os.path.ismount(location):
            message = output.decode("utf-8", "replace").replace(password, "[redacted]").strip()
            raise RuntimeError(message or "macOS could not mount the WebDAV volume.")
    finally:
        os.close(terminal)


def main(executable, selector, location):
    with tempfile.TemporaryDirectory(prefix="mtpfinder-") as scratch:
        bridge = Bridge(executable, selector, scratch)
        try:
            provider = Provider(bridge)
            password = secrets.token_urlsafe(32)
            app = WsgiDAVApp({
                "provider_mapping": {"/": provider},
                "simple_dc": {"user_mapping": {"*": {"mtp": {"password": password}}}},
                "http_authenticator": {"accept_basic": False, "accept_digest": True, "default_to_digest": True},
                "dir_browser": {"enable": False}, "property_manager": True, "verbose": 0,
            })
            server = Server(("127.0.0.1", 0), app, numthreads=4)
            server.prepare()
            thread = threading.Thread(target=server.serve, daemon=True)
            thread.start()
            try:
                port = server.bind_addr[1]
                mount(f"http://127.0.0.1:{port}/", location, bridge.name, password)
                print(json.dumps({"ready": True}), flush=True)
                while os.path.ismount(location) and bridge.process.poll() is None:
                    time.sleep(0.7)
            finally:
                server.stop()
                thread.join(timeout=5)
        finally:
            bridge.close()


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except Exception as error:
        print(json.dumps({"error": str(error), "code": getattr(error, "code", errno.EIO)}), flush=True)
        sys.exit(1)
