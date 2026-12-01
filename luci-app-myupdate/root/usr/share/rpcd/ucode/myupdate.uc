'use strict';

import * as fs from 'fs';
import * as uci from 'uci';

const CONFIG = 'myupdate';
const TOKEN = '/etc/myupdate/token';
const STATUS = '/tmp/myupdate/status.json';
const RUNTIME = '/tmp/myupdate';
const REQUEST = RUNTIME + '/request';
const LOCK = RUNTIME + '/task.lock';

function cursor() { return uci.cursor(); }
function idle_status(message) {
	return {
		state: 'idle', message: message || '尚未检查更新', current_version: '', latest_version: '',
		update_available: false, image_ready: false, image_verified: false, busy: false, updated_at: ''
	};
}
function process_alive(pid) {
	return type(pid) == 'string' && match(pid, /^[0-9]+$/) && fs.access('/proc/' + pid) === true;
}
function process_command(pid) {
	if (type(pid) != 'string' || !match(pid, /^[0-9]+$/) || fs.access('/proc/' + pid) !== true)
		return '';
	return fs.readfile('/proc/' + pid + '/cmdline') || '';
}
function process_is_scheduler(pid) {
	return index(process_command(pid), 'scheduler.sh') >= 0;
}
function process_is_task_shell(pid) {
	return index(process_command(pid), 'task.sh') >= 0;
}
function process_is_task_process(pid) {
	let command = process_command(pid);
	return index(command, 'task.sh') >= 0 || index(command, 'sysupgrade') >= 0;
}
function process_is_sysupgrade(pid) {
	return index(process_command(pid), 'sysupgrade') >= 0;
}
function clear_stale_runtime() {
	let upload_id = trim(fs.readfile(RUNTIME + '/task-upload-id') || fs.readfile(RUNTIME + '/dispatch/upload-id') || '');
	if (match(upload_id, /^u[0-9a-z]+-[0-9a-z]+$/))
		fs.unlink(RUNTIME + '/manual-upload-' + upload_id + '.bin');
	let gate_pid = trim(fs.readfile(RUNTIME + '/upgrade-gate/pid') || '');
	if (gate_pid == '' || !process_alive(gate_pid)) {
		fs.unlink(RUNTIME + '/upgrade-gate/pid');
		fs.rmdir(RUNTIME + '/upgrade-gate');
	}
	fs.unlink(RUNTIME + '/task.pid');
	fs.unlink(RUNTIME + '/task-owner');
	fs.unlink(RUNTIME + '/task-action');
	fs.unlink(RUNTIME + '/task-id');
	fs.unlink(RUNTIME + '/task-upload-id');
	fs.unlink(RUNTIME + '/task-child.pid');
	fs.unlink(RUNTIME + '/cancel');
	fs.unlink(RUNTIME + '/progress.json');
	fs.unlink(RUNTIME + '/progress.tmp');
	fs.unlink(RUNTIME + '/dispatch/action');
	fs.unlink(RUNTIME + '/dispatch/id');
	fs.unlink(RUNTIME + '/dispatch/upload-id');
	fs.rmdir(RUNTIME + '/dispatch');
	fs.rmdir(LOCK);
}
function stale_status_result(status) {
	let previous_state = status.state;
	clear_stale_runtime();
	if ([ 'checked', 'current', 'downloaded', 'error', 'cancelled' ].indexOf(previous_state) >= 0) {
		status.busy = false;
		return status;
	}
	status.state = 'error';
	status.message = '后台任务进程已退出；最后阶段：' + (status.message || '未知阶段');
	status.busy = false;
	return status;
}

function read_status() {
	let raw = fs.readfile(STATUS);
	let status = idle_status();
	if (raw != null && raw != '') {
		try {
			status = json(raw);
			if (type(status) != 'object' || status == null || type(status.state) != 'string' || status.state == '')
				status = { state: 'error', message: '状态文件内容无效', busy: false };
		}
		catch (e) { status = { state: 'error', message: '状态文件无法解析', busy: false }; }
	}
	let action = trim(fs.readfile(RUNTIME + '/task-action') || status.action || '');
	let owner = trim(fs.readfile(RUNTIME + '/task-owner') || '');
	let pid = trim(fs.readfile(RUNTIME + '/task.pid') || '');
	let scheduler_pid = trim(fs.readfile(RUNTIME + '/scheduler.pid') || '');
	let sysupgrade_pid = trim(fs.readfile(RUNTIME + '/sysupgrade.pid') || '');
	let native_upgrade_alive = process_is_sysupgrade(sysupgrade_pid);
	let scheduler_alive = process_is_scheduler(scheduler_pid);

	// Correlate every visible state with the unique request ID. An old
	// terminal status must never be mistaken for a newly queued/running task
	// merely because both happen to use the same action name.
	let pending_action = trim(fs.readfile(REQUEST + '/action') ||
		fs.readfile(RUNTIME + '/dispatch/action') || '');
	let pending_id = trim(fs.readfile(REQUEST + '/id') ||
		fs.readfile(RUNTIME + '/dispatch/id') || '');
	if (pending_action != '' && (pending_id == '' || status.task_id != pending_id)) {
		let labels = {
			check: '检查更新', download: '下载并验证固件',
			upload: '验证手动上传的固件', upgrade: '执行固件升级'
		};
		status.state = 'queued';
		status.action = pending_action;
		status.task_id = pending_id;
		status.message = (labels[pending_action] || '任务') + '已排队，等待后台服务接管';
		status.busy = true;
	}
	if (fs.access(LOCK) === true) {
		let locked_action = trim(fs.readfile(RUNTIME + '/task-action') ||
			fs.readfile(RUNTIME + '/dispatch/action') || fs.readfile(REQUEST + '/action') || '');
		let locked_id = trim(fs.readfile(RUNTIME + '/task-id') ||
			fs.readfile(RUNTIME + '/dispatch/id') || fs.readfile(REQUEST + '/id') || '');
		let labels = {
			check: '正在检查更新',
			download: '正在下载并验证固件',
			upload: '正在验证手动上传的固件',
			upgrade: '正在执行固件升级'
		};
		// The lock is the execution authority. If its ID differs from the
		// persisted status ID, synthesize a startup state for this exact task.
		if (locked_id == '' || status.task_id != locked_id || status.state == 'idle') {
			status.state = 'running';
			status.action = locked_action || 'starting';
			status.task_id = locked_id;
			status.message = labels[locked_action] || '后台任务正在启动，正在写入本次任务编号';
			status.busy = true;
		}
		action = locked_action || status.action || '';
		let owner_alive = process_is_scheduler(owner) || process_is_task_shell(owner);
		let task_alive = process_is_task_process(pid);
		let child_pid = trim(fs.readfile(RUNTIME + '/task-child.pid') || '');
		let child_expected = split(trim(fs.readfile(RUNTIME + '/task-child.pid') || ''), '\n')[1] || '';
		let child_command = process_command(child_pid);
		let child_alive = match(child_pid, /^[0-9]+$/) &&
			match(child_expected, /^[A-Za-z0-9_.+-]+$/) &&
			index(child_command, child_expected) >= 0;

		// A live sysupgrade or the task shell at the upgrading commit point is
		// never cancelled. If that process has exited, stale recovery may proceed.
		if (status.state == 'upgrading' &&
		    (native_upgrade_alive || process_is_sysupgrade(pid) || process_is_task_shell(pid)))
			return status;
		if ((action == 'upgrade' || locked_action == 'upgrade') && process_is_sysupgrade(pid))
			return status;

		if (fs.access(RUNTIME + '/cancel') === true && status.state != 'upgrading') {
			if ([ 'checked', 'current', 'downloaded', 'error', 'cancelled' ].indexOf(status.state) >= 0) {
				fs.unlink(RUNTIME + '/cancel');
				status.busy = false;
				return status;
			}
			if (owner_alive || task_alive || child_alive) {
				status.state = 'cancelling';
				status.message = '已收到停止请求，正在结束任务和清理临时文件';
				status.busy = true;
				return status;
			}
			return stale_status_result(status);
		}
		if (!scheduler_alive && action != 'upgrade' && status.state != 'upgrading') {
			fs.writefile(RUNTIME + '/cancel', 'scheduler stopped\n');
			fs.unlink(RUNTIME + '/progress.json');
			if (owner_alive || task_alive || child_alive) {
				status.state = 'cancelling';
				status.message = '后台服务已停止，正在请求任务退出';
				status.busy = true;
				return status;
			}
			return stale_status_result(status);
		}
		if ((owner != '' && !owner_alive && !task_alive) ||
		    (owner == '' && pid != '' && !task_alive)) {
			if (child_alive) {
				fs.writefile(RUNTIME + '/cancel', 'orphaned helper\n');
				status.state = 'cancelling';
				status.message = '任务进程已退出，正在清理遗留辅助进程';
				status.busy = true;
				return status;
			}
			return stale_status_result(status);
		}
		if (owner != '' && !owner_alive && task_alive && action != 'upgrade' && locked_action != 'upgrade') {
			fs.writefile(RUNTIME + '/cancel', 'orphaned task\n');
			status.state = 'cancelling';
			status.message = '任务调度进程异常退出，正在请求后台任务清理';
			status.busy = true;
			return status;
		}
	}
	else if (status.state == 'upgrading' && (native_upgrade_alive || process_is_sysupgrade(pid) || process_is_task_shell(pid))) {
		status.busy = true;
		return status;
	}
	else if (pending_action == '' && (status.busy === true || [ 'running', 'downloading', 'verifying', 'upgrading', 'cancelling' ].indexOf(status.state) >= 0)) {
		fs.unlink(RUNTIME + '/progress.json');
		status.state = 'error';
		status.message = '任务进程已结束，但未收到完成状态；最后阶段：' + (status.message || '未知阶段');
		status.busy = false;
		return status;
	}
	let progress_raw = fs.readfile(RUNTIME + '/progress.json');
	if (progress_raw != null && progress_raw != '') {
		try {
			let progress = json(progress_raw);
			// Progress is task-scoped. Ignore legacy, malformed, or stale records
			// unless both IDs exist and exactly match the currently displayed task.
			if (progress.task_id != null && status.task_id != null && progress.task_id == status.task_id) {
				status.download_percent = progress.percent ?? 0;
				status.downloaded_bytes = progress.downloaded_bytes ?? 0;
				status.total_bytes = progress.total_bytes ?? 0;
				status.download_phase = progress.phase ?? '';
				status.download_estimated = progress.estimated === true;
			}
		} catch (e) {}
	}
	return status;
}
function get_config() {
	let c = cursor(), out = {};
	// rpcd may keep the ucode module alive across calls. Explicitly reload the
	// committed UCI file so the LuCI page never renders a stale cached value.
	if (c.load(CONFIG) !== true)
		return { config_error: '无法重新加载 MyUpdate 配置：' + (uci.error() || '未知 UCI 错误') };
	for (let key in [ 'repo_url', 'repo_owner', 'repo_name', 'repo_visibility', 'release_channel', 'upgrade_mode',
		'check_interval', 'auto_upgrade_time', 'minisign_public_key', 'allow_downgrade' ])
		out[key] = c.get(CONFIG, 'main', key) ?? '';
	out.allow_downgrade = c.get(CONFIG, 'main', 'allow_downgrade') ?? '0';

	// Return UCI lists as an array for LuCI DynamicList. Convert the legacy
	// newline-delimited scalar to the same shape so existing settings migrate
	// naturally when the user next saves the form.
	let keep_paths = c.get(CONFIG, 'main', 'custom_keep_paths');
	out.custom_keep_paths = [];
	if (type(keep_paths) == 'array')
		out.custom_keep_paths = keep_paths;
	else if (type(keep_paths) == 'string')
		for (let path in split(keep_paths, '\n'))
			if (path != '') out.custom_keep_paths[length(out.custom_keep_paths)] = path;

	if (!out.repo_url && out.repo_owner && out.repo_name)
		out.repo_url = 'https://github.com/' + out.repo_owner + '/' + out.repo_name;
	out.token_configured = !!trim(fs.readfile(TOKEN) || '');
	// This repository is the public upstream used by the default build.
	// A stale "private" UCI value from the former UI must not force users
	// to enter a token for a repository which is publicly readable.
	let normalized_repo = replace(replace(trim(out.repo_url || ''), /\.git$/, ''), /\/$/, '');
	if (normalized_repo == 'https://github.com/RodmanWang/mylede')
		out.repo_visibility = 'public';
	else
		out.repo_visibility = out.repo_visibility == 'private' ? 'private' : 'public';
	return out;
}
function valid_string(v, max) {
	return type(v) == 'string' && length(v) <= max && index(v, '\n') < 0 && index(v, '\r') < 0;
}
function safe_missing_keep_path(path) {
	let parts = split(path, '/'), current = '';
	// Missing targets are harmless: the backup preparation script skips them.
	// Still reject any existing symlink or non-directory parent component.
	for (let i = 1; i < length(parts) - 1; i++) {
		current += '/' + parts[i];
		let parent = fs.lstat(current);
		if (parent == null) return true;
		if (parent.type != 'directory' || fs.realpath(current) != current) return false;
	}
	return true;
}
function current_keep_path_set(c) {
	let raw = c.get(CONFIG, 'main', 'custom_keep_paths');
	let paths = type(raw) == 'array' ? raw : (type(raw) == 'string' ? split(raw, '\n') : []);
	let existing = {};
	for (let path in paths)
		if (path != '') existing[path] = true;
	return existing;
}
function parse_keep_paths(value, existing) {
	if (type(value) != 'string' || length(value) > 8192 || index(value, '\r') >= 0)
		return null;
	let paths = [], seen = {};
	for (let path in split(value, '\n')) {
		if (path == '') continue;
		if (!match(path, /^\/[A-Za-z0-9._/@+-]+$/) || path == '/' ||
		    match(path, /(^|\/)\.\.?($|\/)/))
			return null;
		for (let prefix in [ '/proc', '/sys', '/dev', '/tmp', '/rom', '/overlay' ])
			if (path == prefix || substr(path, 0, length(prefix) + 1) == prefix + '/')
				return null;
		// Existing entries must remain removable even if the target has
		// disappeared or changed type since it was first added. New entries
		// still receive the full filesystem and symlink validation.
		if (!(path in existing)) {
			let info = fs.lstat(path);
			if (info == null) {
				if (!safe_missing_keep_path(path)) return null;
			}
			else {
				let resolved = fs.realpath(path);
				if ((info.type != 'file' && info.type != 'directory') || resolved != path) return null;
			}
		}
		if (seen[path]) return null;
		seen[path] = true;
		paths[length(paths)] = path;
	}
	return paths;
}
function blocked_keep_path(path) {
	for (let prefix in [ '/proc', '/sys', '/dev', '/tmp', '/rom', '/overlay' ])
		if (path == prefix || substr(path, 0, length(prefix) + 1) == prefix + '/') return true;
	return false;
}
function valid_browser_directory(path) {
	if (type(path) != 'string' || length(path) > 512 || substr(path, 0, 1) != '/' ||
	    index(path, '\n') >= 0 || index(path, '\r') >= 0 || index(path, '\\') >= 0 ||
	    index(path, '\t') >= 0 || index(path, '\0') >= 0 || blocked_keep_path(path))
		return false;
	if (path != '/') {
		if (substr(path, 1, 1) == '/' || substr(path, length(path) - 1, 1) == '/')
			return false;
		let first = true;
		for (let part in split(path, '/')) {
			if (first) { first = false; continue; }
			if (part == '' || part == '.' || part == '..') return false;
		}
	}
	let resolved = fs.realpath(path), info = fs.lstat(path);
	return resolved == path && info != null && info.type == 'directory';
}
function list_keep_paths(path) {
	if (!valid_browser_directory(path)) return { ok: false, error: '目录不存在、不可访问或包含不允许的路径组件' };
	let names = fs.lsdir(path);
	if (names == null) return { ok: false, error: '无法读取目录：' + (fs.error() || '权限不足或目录不可访问') };
	let entries = [], truncated = length(names) > 300;
	for (let name in names) {
		if (length(entries) >= 300) break;
		if (name == '.' || name == '..' || index(name, '/') >= 0 || index(name, '\n') >= 0 || index(name, '\r') >= 0)
			continue;
		let child = path == '/' ? '/' + name : path + '/' + name;
		let info = fs.lstat(child);
		if (info == null || (info.type != 'directory' && info.type != 'file' && info.type != 'symlink')) continue;
		let canonical = fs.realpath(child) == child, blocked = blocked_keep_path(child);
		entries[length(entries)] = {
			name: name, path: child, type: info.type,
			can_open: info.type == 'directory' && canonical && !blocked,
			can_add: (info.type == 'directory' || info.type == 'file') && canonical && !blocked && match(child, /^\/[A-Za-z0-9._/@+-]+$/)
		};
	}
	return { ok: true, path: path, entries: entries, truncated: truncated };
}
function save_config(args) {
	let allowed = { repo_url: 200, repo_owner: 100, repo_name: 100, repo_visibility: 10, release_channel: 10,
		upgrade_mode: 10, check_interval: 6, auto_upgrade_time: 5, minisign_public_key: 256, allow_downgrade: 1 };
	let c = cursor();
	for (let key, max in allowed) {
		if (!(key in args)) continue;
		let value = args[key];
		if (!valid_string(value, max)) return { ok: false, error: '配置字段格式错误：' + key };
		if (key == 'repo_url' && value == '') {
			c.delete(CONFIG, 'main', key);
			continue;
		}
		c.set(CONFIG, 'main', key, value);
	}
	if ('allow_downgrade' in args && args.allow_downgrade != '0' && args.allow_downgrade != '1')
		return { ok: false, error: '允许降级设置无效，只能为 0 或 1' };
	if ('custom_keep_paths' in args) {
		let paths = parse_keep_paths(args.custom_keep_paths, current_keep_path_set(c));
		if (paths == null)
			return { ok: false, error: '自定义保留路径格式无效：请使用绝对路径，每行一条，不要填写根目录或虚拟文件系统路径' };
		// An array value is serialized by UCI as repeated `list` entries.
		// An empty string removes the option when the user clears the field.
		c.set(CONFIG, 'main', 'custom_keep_paths', length(paths) ? paths : '');
	}
	let visibility = args.repo_visibility ?? c.get(CONFIG, 'main', 'repo_visibility');
	let channel = args.release_channel ?? c.get(CONFIG, 'main', 'release_channel');
	let mode = args.upgrade_mode ?? c.get(CONFIG, 'main', 'upgrade_mode');
	let interval = int(args.check_interval ?? c.get(CONFIG, 'main', 'check_interval'));
	let auto_time = args.auto_upgrade_time ?? c.get(CONFIG, 'main', 'auto_upgrade_time') ?? '03:30';
	if (visibility != 'public' && visibility != 'private') return { ok: false, error: '仓库可见性无效' };
	if (channel != 'stable') return { ok: false, error: '更新通道无效' };
	if (!valid_string(auto_time, 5) || !match(auto_time, /^([01][0-9]|2[0-3]):[0-5][0-9]$/))
		return { ok: false, error: '自动升级时间必须为 HH:MM（24 小时制）' };
	c.set(CONFIG, 'main', 'auto_upgrade_time', auto_time);
	if (mode != 'manual' && mode != 'notify' && mode != 'auto') return { ok: false, error: '检查模式无效' };
	if (isNaN(interval) || interval < 900 || interval > 604800) return { ok: false, error: '检查间隔必须为 900 至 604800 秒' };
	if (c.commit(CONFIG) !== true) {
		let reason = uci.error() || '未知 UCI 错误';
		return { ok: false, error: '保存配置失败：' + reason };
	}
	return { ok: true };
}
function set_token(args) {
	let token = args.token;
	if (!valid_string(token, 512) || token == '')
		return { ok: false, error: 'Token 内容为空或包含不允许的换行字符' };
	fs.mkdir('/etc/myupdate', 0o700);
	if (fs.writefile(TOKEN, token + '\n') == null) return { ok: false, error: '无法写入 Token' };
	fs.chmod(TOKEN, 0o600);
	return { ok: true };
}
function create_task_request_dir() {
	// Avoid relying on a newer temporary-directory helper that older LEDE Ucode builds may not expose
	// that newer fs API. Linux procfs provides a kernel-generated UUID, while
	// mkdir remains the atomic operation that arbitrates concurrent requests.
	let uuid = trim(fs.readfile('/proc/sys/kernel/random/uuid') || '');
	if (!match(uuid, /^[0-9a-fA-F-]{36}$/))
		return null;
	let request_dir = RUNTIME + '/request.' + replace(uuid, /-/g, '');
	return fs.mkdir(request_dir, 0o700) === true ? request_dir : null;
}
function cleanup_task_request(temp_dir, action_file) {
	if (action_file != null) fs.unlink(action_file);
	if (temp_dir != null) {
		fs.unlink(temp_dir + '/id');
		fs.unlink(temp_dir + '/upload-id');
		fs.rmdir(temp_dir);
	}
}
function remove_queued_request() {
	if (fs.access(REQUEST) === true) {
		let action = trim(fs.readfile(REQUEST + '/action') || '');
		let upload_id = trim(fs.readfile(REQUEST + '/upload-id') || '');
		fs.unlink(REQUEST + '/action');
		fs.unlink(REQUEST + '/id');
		fs.unlink(REQUEST + '/upload-id');
		if (action == 'upload' && match(upload_id, /^u[0-9a-z]+-[0-9a-z]+$/))
			fs.unlink(RUNTIME + '/manual-upload-' + upload_id + '.bin');
		fs.rmdir(REQUEST);
	}
}
function discard_upload(args) {
	let upload_id = args.upload_id;
	if (type(upload_id) != 'string' || !match(upload_id, /^u[0-9a-z]+-[0-9a-z]+$/))
		return { ok: false, error: '上传文件编号无效' };
	let active_upload_id = trim(fs.readfile(REQUEST + '/upload-id') ||
		fs.readfile(RUNTIME + '/dispatch/upload-id') || fs.readfile(RUNTIME + '/task-upload-id') || '');
	if (active_upload_id == upload_id)
		return { ok: false, error: '上传文件已被后台任务接管，不能删除' };
	fs.unlink(RUNTIME + '/manual-upload-' + upload_id + '.bin');
	return { ok: true };
}
function stop_task() {
	let status = read_status();
	if (!status.busy && [ 'checked', 'current', 'downloaded', 'error', 'cancelled' ].indexOf(status.state) >= 0)
		return { ok: false, error: '当前任务已经结束，无需停止' };
	// sysupgrade itself is never interruptible. The transition gate below
	// serializes preflight cancellation against the final flash commit.
	let active_action = trim(fs.readfile(RUNTIME + '/task-action') ||
		fs.readfile(RUNTIME + '/dispatch/action') || fs.readfile(REQUEST + '/action') || '');
	let active_pid = trim(fs.readfile(RUNTIME + '/task.pid') || '');
	let active_id = trim(fs.readfile(RUNTIME + '/task-id') ||
		fs.readfile(RUNTIME + '/dispatch/id') || fs.readfile(REQUEST + '/id') || '');
	if (fs.access(LOCK) === true && active_action == '' && active_id == '')
		return { ok: false, error: '后台任务正在初始化，请稍后重试停止操作' };
	if (status.state == 'upgrading' || active_action == 'upgrade' && process_is_sysupgrade(active_pid))
		return { ok: false, error: '升级已经进入 sysupgrade 刷写阶段，不支持停止；请勿断电或重启设备' };

	let queued_id = trim(fs.readfile(REQUEST + '/id') || fs.readfile(RUNTIME + '/dispatch/id') || '');
	let queued_action = trim(fs.readfile(REQUEST + '/action') || fs.readfile(RUNTIME + '/dispatch/action') || '');
	let queued_upload_id = trim(fs.readfile(REQUEST + '/upload-id') || fs.readfile(RUNTIME + '/dispatch/upload-id') || '');
	remove_queued_request();
	if (fs.access(LOCK) !== true) {
		if (queued_action == 'upload' && match(queued_upload_id, /^u[0-9a-z]+-[0-9a-z]+$/))
			fs.unlink(RUNTIME + '/manual-upload-' + queued_upload_id + '.bin');
		fs.unlink(RUNTIME + '/dispatch/upload-id');
		fs.unlink(RUNTIME + '/dispatch/action');
		fs.unlink(RUNTIME + '/dispatch/id');
		fs.rmdir(RUNTIME + '/dispatch');
		fs.unlink(RUNTIME + '/progress.json');
		if (queued_action == '' && queued_id == '')
			return { ok: false, error: '当前没有正在运行或排队的任务' };
		let cancelled = '{"state":"cancelled","action":"' + queued_action + '","task_id":"' + queued_id +
			'","message":"排队任务已取消；可以重新发起操作","busy":false}\n';
		fs.writefile(STATUS + '.tmp', cancelled);
		fs.chmod(STATUS + '.tmp', 0o600);
		fs.rename(STATUS + '.tmp', STATUS);
		return { ok: true, stopped: true, task_id: queued_id, message: '排队任务已取消，可以重新发起操作' };
	}

	let upgrade_gate = RUNTIME + '/upgrade-gate';
	let gate_held = false;
	if (active_action == 'upgrade') {
		if (fs.mkdir(upgrade_gate, 0o700) !== true) {
			let gate_pid = trim(fs.readfile(upgrade_gate + '/pid') || '');
			if (gate_pid != '' && !process_alive(gate_pid)) {
				fs.unlink(upgrade_gate + '/pid');
				fs.rmdir(upgrade_gate);
			}
			if (fs.mkdir(upgrade_gate, 0o700) !== true)
				return { ok: false, error: '升级正在切换到刷写阶段，请稍后重试停止操作' };
		}
		gate_held = true;
		let self_stat = fs.readfile('/proc/self/stat') || '';
		let self_sep = index(self_stat, ' ');
		let self_pid = self_sep > 0 ? substr(self_stat, 0, self_sep) : '';
		if (!match(self_pid, /^[0-9]+$/) || fs.writefile(upgrade_gate + '/pid', self_pid + '\n') == null) {
			fs.unlink(upgrade_gate + '/pid');
			fs.rmdir(upgrade_gate);
			return { ok: false, error: '无法取得升级状态切换锁，请稍后重试' };
		}
		fs.chmod(upgrade_gate + '/pid', 0o600);
		let latest = read_status();
		let latest_pid = trim(fs.readfile(RUNTIME + '/task.pid') || '');
		if (latest.state == 'upgrading' || process_is_sysupgrade(latest_pid)) {
			fs.unlink(upgrade_gate + '/pid');
			fs.rmdir(upgrade_gate);
			return { ok: false, error: '升级已经进入 sysupgrade 刷写提交阶段，不支持停止；请勿断电或重启设备' };
		}
	}

	if (fs.writefile(RUNTIME + '/cancel', 'user requested stop\n') == null) {
		if (gate_held) {
			fs.unlink(upgrade_gate + '/pid');
			fs.rmdir(upgrade_gate);
		}
		return { ok: false, error: '无法发送停止请求：' + (fs.error() || '未知文件系统错误') };
	}
	fs.chmod(RUNTIME + '/cancel', 0o600);
	if (gate_held) {
		fs.unlink(upgrade_gate + '/pid');
		fs.rmdir(upgrade_gate);
	}
	return { ok: true, stopping: true, task_id: status.task_id || '', message: '已发送停止请求；任务退出并完成清理后才会显示已停止' };
}
function start_task(action, upload_id) {
	if (action != 'check' && action != 'download' && action != 'upload' && action != 'upgrade')
		return { ok: false, error: '操作无效' };
	if (action == 'upload' && (type(upload_id) != 'string' || !match(upload_id, /^u[0-9a-z]+-[0-9a-z]+$/)))
		return { ok: false, error: '手动上传任务编号无效，请重新上传固件' };
	if (action == 'upload' && fs.access(RUNTIME + '/manual-upload-' + upload_id + '.bin') !== true)
		return { ok: false, error: '上传的固件文件不存在或上传未完成，请重新上传' };

	let temp_dir = null, action_file = null, error = null, stage = '初始化';

	try {
		if (fs.access(RUNTIME) !== true &&
		    fs.mkdir(RUNTIME, 0o700) !== true &&
		    fs.access(RUNTIME) !== true)
			return { ok: false, error: '无法创建 MyUpdate 运行目录：' + (fs.error() || '未知文件系统错误') };

		stage = '读取后台任务状态';
		let status = read_status();
		let current_task_pid = trim(fs.readfile(RUNTIME + '/task.pid') || '');
		if (status.state == 'upgrading' || process_is_sysupgrade(current_task_pid))
			return { ok: false, error: 'sysupgrade 正在执行，不能提交新的任务；请等待设备升级结束' };
		let active = fs.access(LOCK) === true;
		if (active) {
			let active_action = trim(fs.readfile(RUNTIME + '/task-action') || status.action || '');
			if (active_action == 'upgrade' || status.action == 'upgrade' || status.state == 'upgrading')
				return { ok: false, error: '升级任务正在执行，不能中断或替换升级任务' };
			return { ok: false, error: '已有任务正在执行（' + (active_action || '启动中') + '），请等待完成或使用“停止任务”后再操作' };
		}

		stage = '检查后台调度器';
		let scheduler_pid = trim(fs.readfile(RUNTIME + '/scheduler.pid') || '');
		if (!process_is_scheduler(scheduler_pid))
			return { ok: false, error: 'MyUpdate 后台服务未运行，请先执行 /etc/init.d/myupdate start' };

		// Do not replace a request that has already been accepted into the queue.
		let queued_action = trim(fs.readfile(REQUEST + '/action') || '');
		if (queued_action != '')
			return { ok: false, error: '已有任务（' + queued_action + '）正在排队，请等待后台服务接管或先停止任务' };


		// Publish a complete request by atomically renaming a private temporary
		// directory. The rpcd handler never forks or waits for a child process.
		stage = '创建原子任务请求目录';
		temp_dir = create_task_request_dir();
		if (temp_dir == null)
			return { ok: false, error: '无法创建任务请求：' + (fs.error() || '未知文件系统错误') };

		let request_id = substr(temp_dir, length(RUNTIME) + 1);
		stage = '写入任务请求内容';
		action_file = temp_dir + '/action';
		if (fs.writefile(action_file, action + '\n') == null)
			error = '无法写入任务请求：' + (fs.error() || '未知文件系统错误');
		else if (fs.chmod(action_file, 0o600) !== true)
			error = '无法设置任务请求权限：' + (fs.error() || '未知文件系统错误');
		else if (fs.writefile(temp_dir + '/id', request_id + '\n') == null)
			error = '无法写入任务编号：' + (fs.error() || '未知文件系统错误');
		else if (fs.chmod(temp_dir + '/id', 0o600) !== true)
			error = '无法设置任务编号权限：' + (fs.error() || '未知文件系统错误');
		else if (action == 'upload' && fs.writefile(temp_dir + '/upload-id', upload_id + '\n') == null)
			error = '无法记录手动上传文件编号：' + (fs.error() || '未知文件系统错误');
		else if (action == 'upload' && fs.chmod(temp_dir + '/upload-id', 0o600) !== true)
			error = '无法设置手动上传编号权限：' + (fs.error() || '未知文件系统错误');
		else {
			stage = '发布任务请求队列';
			if (fs.rename(temp_dir, REQUEST) !== true)
				error = '任务队列已被占用或无法发布请求：' + (fs.error() || '未知文件系统错误');
			else {
				temp_dir = null;
				action_file = null;
				return { ok: true, queued: true, task_id: request_id, message: '任务请求已排队，后台服务将在数秒内执行' };
			}
		}
	}
	catch (e) {
		error = '提交任务请求时发生 Ucode 异常（' + stage + '）：' + (e && e.message ? e.message : e);
	}

	cleanup_task_request(temp_dir, action_file);
	return { ok: false, error: error || '提交任务请求失败' };
}
return { myupdate: {
	get_status: { call: function() { return read_status(); } },
	get_config: { call: function() { return get_config(); } },
	list_keep_paths: { args: { path: 'String' }, call: function(request) { return list_keep_paths(request.args.path); } },
	save_config: { args: { repo_url: 'String', repo_owner: 'String', repo_name: 'String', repo_visibility: 'String', release_channel: 'String',
		upgrade_mode: 'String', check_interval: 'String', auto_upgrade_time: 'String', minisign_public_key: 'String', allow_downgrade: 'String',
		custom_keep_paths: 'String' },
		call: function(request) { return save_config(request.args); } },
	set_token: { args: { token: 'String' }, call: function(request) { return set_token(request.args); } },
	start_check: { call: function() { return start_task('check'); } },
	start_download: { call: function() { return start_task('download'); } },
	start_upload: { args: { upload_id: 'String' }, call: function(request) {
		let upload_id = request.args.upload_id;
		let result = start_task('upload', upload_id);
		if (!result.ok && type(upload_id) == 'string' && match(upload_id, /^u[0-9a-z]+-[0-9a-z]+$/))
			fs.unlink(RUNTIME + '/manual-upload-' + upload_id + '.bin');
		return result;
	} },
	discard_upload: { args: { upload_id: 'String' }, call: function(request) { return discard_upload(request.args); } },
	start_upgrade: { call: function() { return start_task('upgrade'); } },
	stop_task: { call: function() { return stop_task(); } }
} };
