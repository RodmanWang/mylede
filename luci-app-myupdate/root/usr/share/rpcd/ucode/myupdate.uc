'use strict';

import * as fs from 'fs';
import * as uci from 'uci';

const CONFIG = 'myupdate';
const TOKEN = '/etc/myupdate/token';
const STATUS = '/tmp/myupdate/status.json';
const RUNTIME = '/tmp/myupdate';
const TOKEN_PENDING = RUNTIME + '/token.pending';
const SERVICE_RUNTIME = '/var/run/myupdate';
const REQUEST = RUNTIME + '/request';
const LOCK = RUNTIME + '/task.lock';

function cursor() { return uci.cursor(); }
function committed_cursor() {
	if (fs.access(RUNTIME) !== true && fs.mkdir(RUNTIME) !== true && fs.access(RUNTIME) !== true)
		return null;
	if (fs.chmod(RUNTIME, 0o700) !== true)
		return null;
	let delta = RUNTIME + '/uci-committed';
	if (fs.access(delta) !== true && fs.mkdir(delta) !== true && fs.access(delta) !== true)
		return null;
	if (fs.chmod(delta, 0o700) !== true)
		return null;
	// An isolated delta directory prevents /tmp/.uci Save-only changes from
	// being mistaken for committed settings during page refresh.
	return uci.cursor('/etc/config', delta);
}
function idle_status(message) {
	return {
		state: 'idle', message: message || '尚未检查更新', current_version: '', latest_version: '',
		update_available: false, image_ready: false, image_verified: false, busy: false, updated_at: ''
	};
}
function process_alive(pid) {
	return type(pid) == 'string' && match(pid, /^[0-9]+$/) && fs.access('/proc/' + pid) === true;
}
function process_is_upgrade_process(pid) {
	if (!process_alive(pid))
		return false;
	let comm = trim(fs.readfile('/proc/' + pid + '/comm') || '');
	let cmdline = fs.readfile('/proc/' + pid + '/cmdline') || '';
	return comm == 'sysupgrade' || match(cmdline, /sysupgrade/) || match(cmdline, /task\.sh/);
}
function clear_stale_runtime() {
	fs.unlink(RUNTIME + '/task.pid');
	fs.unlink(RUNTIME + '/task-owner');
	fs.unlink(RUNTIME + '/task-action');
	fs.unlink(RUNTIME + '/cancel');
	fs.unlink(RUNTIME + '/progress.json');
	fs.unlink(RUNTIME + '/progress.tmp');
	fs.rmdir(LOCK);
}
function read_status() {
	let raw = fs.readfile(STATUS);
	let status = idle_status();
	if (raw != null && raw != '') {
		try { status = json(raw); }
		catch (e) { status = { state: 'error', message: '状态文件无法解析', busy: false }; }
	}
	let action = trim(fs.readfile(RUNTIME + '/task-action') || status.action || '');
	let owner = trim(fs.readfile(RUNTIME + '/task-owner') || '');
	let pid = trim(fs.readfile(RUNTIME + '/task.pid') || '');
	let scheduler_pid = trim(fs.readfile(SERVICE_RUNTIME + '/scheduler.pid') || '');
	let scheduler_alive = process_alive(scheduler_pid);
	status.scheduler_running = scheduler_alive;

	// A request is published before the scheduler acquires the task lock.
	// During that window (and while the scheduler claims / dispatches it),
	// expose the queued action instead of returning a stale idle status.
	let pending_action = trim(fs.readfile(REQUEST + '/action') ||
		fs.readfile(RUNTIME + '/dispatch/action') || '');
	if (pending_action != '' && status.busy !== true) {
		let labels = {
			check: '检查更新', download: '下载并验证固件',
			upload: '验证手动上传的固件', upgrade: '执行固件升级', reset: '恢复出厂设置'
		};
		status.state = 'queued';
		status.action = pending_action;
		status.message = (labels[pending_action] || '任务') + '已排队，等待后台服务接管';
		status.busy = true;
	}
	if (fs.access(LOCK) === true) {
		let owner_alive = process_alive(owner);
		let task_alive = process_alive(pid);
		// A live upgrade PID is always protected, including sysupgrade after exec.
		if ((action == 'upgrade' || action == 'reset') && task_alive)
			return status;
		// Old package versions did not persist PIDs. Only reclaim their lock
		// when no busy state remains; never guess that a live task is stale.
		// Do not reclaim a lock merely because both task PID files are absent.
		// task.sh removes task.pid/task-owner before rmdir(lock) in its EXIT trap;
		// a concurrent status poll in that tiny completion window must preserve
		// the terminal status (checked/current/downloaded/error/cancelled).
		// scheduler.sh is the sole authority for recovering genuinely stale locks.
		if ((owner != '' && !owner_alive && !task_alive) ||
		    (owner == '' && pid != '' && !task_alive)) {
			// Reclaim only the stale runtime lock. Never delete STATUS here:
			// the last Release/manifest/download stage is essential diagnostics,
			// and may already contain a successful terminal result.
			clear_stale_runtime();
			status.state = 'error';
			status.message = '后台任务进程已退出；最后阶段：' + (status.message || '未知阶段');
			status.busy = false;
			return status;
		}
		if (owner != '' && !owner_alive && task_alive) {
			fs.writefile(RUNTIME + '/cancel', 'orphaned task\n');
			return status;
		}
	}
	else if (status.state == 'upgrading' && process_is_upgrade_process(pid)) {
		// The scheduler may exit after task.sh execs sysupgrade. Preserve the
		// upgrading state while the task/sysupgrade process is still alive.
		status.busy = true;
		return status;
	}
	else if (pending_action == '' && (status.busy === true || index([ 'running', 'downloading', 'verifying', 'upgrading' ], status.state) >= 0)) {
		// Preserve the last task stage when the task process ended without a final status.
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
			status.download_percent = progress.percent ?? 0;
			status.downloaded_bytes = progress.downloaded_bytes ?? 0;
			status.total_bytes = progress.total_bytes ?? 0;
			status.download_phase = progress.phase ?? '';
		} catch (e) {}
	}
	return status;
}
function get_config() {
	let c = committed_cursor(), out = {};
	if (c == null) return { config_error: '无法创建只读 UCI 配置读取上下文' };
	// rpcd may keep the ucode module alive across calls. Explicitly reload the
	// committed UCI file so the LuCI page never renders a stale cached value.
	if (c.load(CONFIG) !== true)
		return { config_error: '无法重新加载 MyUpdate 配置：' + (uci.error() || '未知 UCI 错误') };
	// Recover a volatile token staged by this page if Apply was initiated
	// elsewhere in LuCI and the original page's uci-applied listener was absent.
	if (c.get(CONFIG, 'main', '_token_pending') == '1') {
		let applied = apply_pending_token();
		if (!applied || !applied.ok)
			out.token_apply_error = applied && applied.error ? applied.error : 'GitHub Token 应用失败';
		c = committed_cursor();
		if (c == null || c.load(CONFIG) !== true)
			return { config_error: '无法重新加载 MyUpdate 配置：' + (uci.error() || '未知 UCI 错误') };
	}
	for (let key in [ 'repo_url', 'repo_owner', 'repo_name', 'repo_visibility', 'release_channel', 'upgrade_mode',
		'check_interval', 'auto_upgrade_time', 'minisign_public_key', 'proxy_enabled', 'proxy_url' ])
		out[key] = c.get(CONFIG, 'main', key) ?? '';
	out.proxy_enabled = c.get(CONFIG, 'main', 'proxy_enabled') ?? '0';
	out.proxy_url = c.get(CONFIG, 'main', 'proxy_url') ?? '';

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
	return out;
}
function get_releases() {
	let c = committed_cursor();
	if (c == null || c.load(CONFIG) !== true)
		return { ok: false, error: '无法读取 MyUpdate 配置' };
	let url = c.get(CONFIG, 'main', 'repo_url') || '';
	if (!url) {
		let legacy_owner = c.get(CONFIG, 'main', 'repo_owner') || '';
		let legacy_repo = c.get(CONFIG, 'main', 'repo_name') || '';
		if (legacy_owner && legacy_repo) url = 'https://github.com/' + legacy_owner + '/' + legacy_repo;
	}
	let upgrade_mode = c.get(CONFIG, 'main', 'upgrade_mode') || 'manual';
	let visibility = c.get(CONFIG, 'main', 'repo_visibility') || 'public';
	if (visibility != 'public' && visibility != 'private') return { ok: false, error: '仓库可见性配置无效' };
	let prefix = 'https://github.com/';
	if (substr(url, 0, length(prefix)) != prefix)
		return { ok: false, error: '请先配置有效的 GitHub 仓库地址' };
	let repo_path = substr(url, length(prefix));
	let path_len = length(repo_path);
	if (path_len > 0 && substr(repo_path, path_len - 1, 1) == '/')
		repo_path = substr(repo_path, 0, path_len - 1);
	path_len = length(repo_path);
	if (path_len >= 4 && substr(repo_path, path_len - 4, 4) == '.git')
		repo_path = substr(repo_path, 0, path_len - 4);
	let parts = split(repo_path, '/');
	if (length(parts) != 2 || !match(parts[0], /^[A-Za-z0-9_.-]+$/) || !match(parts[1], /^[A-Za-z0-9_.-]+$/))
		return { ok: false, error: 'GitHub 仓库地址格式无效' };
	let owner = parts[0], repo = parts[1];
	if (visibility == 'private' && trim(fs.readfile(TOKEN) || '') == '')
		return { ok: false, error: '私有仓库尚未配置 GitHub Token' };
	let script = '/usr/libexec/myupdate/github-api.sh';
	if (fs.access(script) !== true)
		return { ok: false, error: 'GitHub API 查询脚本不可用' };
	let proc = fs.popen(script + " '" + owner + "' '" + repo + "' '" + visibility + "' stable __list__", 'r');
	if (proc == null) return { ok: false, error: '无法启动 GitHub Release 查询' };
	let output = trim(proc.read('all') || '');
	let code = proc.close();
	if (code != 0) return { ok: false, error: trim(fs.readfile(RUNTIME + '/api-error') || output || 'GitHub Release 查询失败') };
	let raw = fs.readfile(RUNTIME + '/releases.json');
	if (raw == null) return { ok: false, error: 'Release 列表响应为空' };
	let releases;
	try { releases = json(raw); } catch (e) { return { ok: false, error: 'Release 列表格式无效' }; }
	if (type(releases) != 'array') return { ok: false, error: 'GitHub Release 列表格式无效' };
	let options = [];
	for (let release in releases) {
		if (release.draft === true || release.prerelease === true || !release.tag_name) continue;
		let assets = release.assets ?? [];
		let has_image = false, has_manifest = false, has_signature = false;
		for (let asset in assets) {
			if (match(asset.name ?? '', /\.(bin|img(\.gz)?|itb|trx|chk|ubi|sysupgrade)$/)) has_image = true;
			if (asset.name == 'manifest.json') has_manifest = true;
			if (asset.name == 'manifest.minisig') has_signature = true;
		}
		let body = release.body || '';
		let has_inline_metadata = index(body, '<!-- MYLEDE_OTA_METADATA_V1') >= 0;
		if (!has_image || (!has_inline_metadata && !(has_manifest && has_signature))) continue;
		options[length(options)] = {
			tag: release.tag_name,
			name: release.name || release.tag_name,
			published_at: release.published_at || ''
		};
		if (upgrade_mode == 'auto') break;
	}
	return { ok: true, releases: options };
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
		upgrade_mode: 10, check_interval: 6, auto_upgrade_time: 5, minisign_public_key: 256 };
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
	if (c.save(CONFIG) !== true) {
		let reason = uci.error() || '未知 UCI 错误';
		return { ok: false, error: '暂存配置失败：' + reason };
	}
	return { ok: true };
}
function stage_token(args) {
	let token = args.token;
	if (!valid_string(token, 512) || token == '')
		return { ok: false, error: 'Token 内容为空或包含不允许的换行字符' };
	if (fs.access(RUNTIME) !== true && fs.mkdir(RUNTIME) !== true && fs.access(RUNTIME) !== true)
		return { ok: false, error: '无法创建 Token 暂存目录' };
	let dir = fs.lstat(RUNTIME);
	if (dir == null || dir.type != 'directory' || fs.realpath(RUNTIME) != RUNTIME || fs.chmod(RUNTIME, 0o700) !== true)
		return { ok: false, error: 'Token 暂存目录不安全' };
	if (fs.writefile(TOKEN_PENDING, token + '\n') == null)
		return { ok: false, error: '无法暂存 Token' };
	if (fs.chmod(TOKEN_PENDING, 0o600) !== true) {
		fs.unlink(TOKEN_PENDING);
		return { ok: false, error: '无法设置暂存 Token 的安全权限' };
	}
	return { ok: true };
}
function apply_pending_token() {
	let c = committed_cursor();
	if (c == null || c.load(CONFIG) !== true)
		return { ok: false, error: '无法读取 MyUpdate 配置：' + (uci.error() || '未知 UCI 错误') };
	if (c.get(CONFIG, 'main', '_token_pending') != '1')
		return { ok: true, applied: false };
	let token = fs.readfile(TOKEN_PENDING);
	if (token == null || trim(token) == '' || !valid_string(trim(token), 512))
		return { ok: false, error: '找不到已暂存的 Token；请重新输入并再次应用' };
	fs.mkdir('/etc/myupdate', 0o700);
	if (fs.writefile(TOKEN, trim(token) + '\n') == null || fs.chmod(TOKEN, 0o600) !== true)
		return { ok: false, error: '无法应用 GitHub Token：' + (fs.error() || '文件写入失败') };
	c.delete(CONFIG, 'main', '_token_pending');
	if (c.commit(CONFIG) !== true)
		return { ok: false, error: 'Token 已写入，但无法清理暂存标记：' + (uci.error() || '未知 UCI 错误') };
	fs.unlink(TOKEN_PENDING);
	return { ok: true, applied: true };
}

function valid_proxy_url(value) {
	if (!valid_string(value, 512) ||
	    !match(value, /^(http|socks5):\/\/[^:@\/\s]+:[^@\/\s]+@(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.-]+):[0-9]{1,5}$/))
		return false;
	let parts = split(value, ':');
	let port = int(parts[length(parts) - 1]);
	return port >= 1 && port <= 65535;
}
function test_proxy(args) {
	let proxy = args.proxy_url;
	if (!valid_proxy_url(proxy))
		return { ok: false, error: '代理地址格式错误，请使用 socks5://user:pass@ip:port 或 http://user:pass@ip:port' };
	if (fs.access(RUNTIME) !== true && fs.mkdir(RUNTIME) !== true && fs.access(RUNTIME) !== true)
		return { ok: false, error: '无法创建代理测试目录' };
	fs.chmod(RUNTIME, 0o700);
	let temp_dir = fs.mkdtemp(RUNTIME + '/proxy-test.XXXXXX');
	if (temp_dir == null)
		return { ok: false, error: '无法创建临时代理测试目录' };
	let url_file = temp_dir + '/url';
	if (fs.writefile(url_file, proxy + '\n') == null || fs.chmod(url_file, 0o600) !== true) {
		fs.unlink(url_file);
		fs.rmdir(temp_dir);
		return { ok: false, error: '无法安全保存临时代理测试配置' };
	}
	let test_script = '/usr/libexec/myupdate/test-proxy.sh';
	if (fs.access(test_script, 'x') !== true) {
		let reason = fs.error() || '文件不存在或没有执行权限';
		fs.unlink(url_file);
		fs.rmdir(temp_dir);
		return { ok: false, error: '代理测试程序不可执行：' + reason + '（' + test_script + '）' };
	}
	// ucode fs.popen() takes a command string, not an argv array.
	// url_file is generated under the fixed runtime directory by mkdtemp().
	let proc = fs.popen(test_script + " '" + url_file + "'", 'r');
	if (proc == null) {
		let reason = fs.error() || '未知系统错误';
		fs.unlink(url_file);
		fs.rmdir(temp_dir);
		return { ok: false, error: '无法启动代理连通性测试程序：' + reason };
	}
	let output = trim(proc.read('all') || '');
	let code = proc.close();
	fs.unlink(url_file);
	fs.rmdir(temp_dir);
	if (code != 0)
		return { ok: false, error: output || '代理连接失败，请检查地址、认证信息和代理服务状态' };
	return { ok: true, message: '代理连接成功，GitHub API 可正常访问' };
}

function cleanup_task_request(temp_dir, action_file) {
	try {
		if (action_file != null) fs.unlink(action_file);
		if (temp_dir != null) fs.rmdir(temp_dir);
	}
	catch (e) {}
}
function remove_queued_request() {
	if (fs.access(REQUEST) === true) {
		fs.unlink(REQUEST + '/action');
		fs.rmdir(REQUEST);
	}
}
function stop_task() {
	let status = read_status();
	let active_action = trim(fs.readfile(RUNTIME + '/task-action') ||
		fs.readfile(RUNTIME + '/dispatch/action') ||
		fs.readfile(REQUEST + '/action') || status.action || '');
	if (status.state == 'upgrading' || status.state == 'resetting')
		return { ok: false, error: status.state == 'resetting' ? '恢复出厂设置已经开始，不能停止；请勿断电或重启设备' : '升级任务已经进入 sysupgrade 阶段，不支持停止；请勿断电或重启设备' };

	remove_queued_request();
	if (fs.access(LOCK) !== true) {
		fs.unlink(RUNTIME + '/dispatch/action');
		fs.rmdir(RUNTIME + '/dispatch');
		fs.unlink(RUNTIME + '/progress.json');
		fs.writefile(STATUS, '{"state":"cancelled","action":"","message":"任务已停止；可以重新发起操作","busy":false}\n');
		return { ok: true, stopped: true, message: '排队任务已取消，可以重新发起操作' };
	}

	// Serialize stop requests against the final sysupgrade commit point.
	// If task.sh owns the gate, retry rather than racing the non-cancellable transition.
	let gate = RUNTIME + '/upgrade-commit.lock';
	if (fs.mkdir(gate, 0o700) !== true)
		return { ok: false, error: '任务正在切换升级状态，请稍后重试停止操作' };
	status = read_status();
	if (status.state == 'upgrading' || status.state == 'resetting') {
		fs.rmdir(gate);
		return { ok: false, error: status.state == 'resetting' ?
			'恢复出厂设置已经进入不可逆阶段，不能停止；请勿断电或重启设备' :
			'升级任务已经进入 sysupgrade 阶段，不支持停止；请勿断电或重启设备' };
	}
	if (fs.writefile(RUNTIME + '/cancel', 'user requested stop\n') == null) {
		let reason = fs.error() || '未知文件系统错误';
		fs.rmdir(gate);
		return { ok: false, error: '无法发送停止请求：' + reason };
	}
	fs.chmod(RUNTIME + '/cancel', 0o600);
	fs.rmdir(gate);
	return { ok: true, stopping: true, message: '已发送停止请求，后台任务正在清理下载进程和临时文件；完成后即可重新操作' };
}
function start_task(action, tag, keep_config, keep_plugin) {
	if (tag != null && tag != '' && (action != 'download' || !match(tag, /^[A-Za-z0-9._+-]{1,128}$/)))
		return { ok: false, error: 'Release Tag 格式无效' };
	if (keep_config == null) keep_config = true;
	if (keep_plugin == null) keep_plugin = true;
	if (type(keep_config) != 'bool' || type(keep_plugin) != 'bool')
		return { ok: false, error: '固件保留选项格式无效' };
	if (action == 'download' && tag != null && tag != '') {
		let config = committed_cursor();
		if (config == null || config.load(CONFIG) !== true)
			return { ok: false, error: '无法读取升级模式配置' };
		if ((config.get(CONFIG, 'main', 'upgrade_mode') || 'manual') == 'auto') {
			let latest = get_releases();
			if (!latest.ok || !latest.releases || !length(latest.releases) || latest.releases[0].tag != tag)
				return { ok: false, error: '自动升级模式只允许安装配置仓库的最新版本' };
		}
	}
	if (action != 'check' && action != 'download' && action != 'upload' && action != 'upgrade' && action != 'reset')
		return { ok: false, error: '操作无效' };

	let temp_dir = null, action_file = null, error = null;
	let stage = '检查运行目录';

	try {
		if (fs.access(RUNTIME) !== true &&
		    fs.mkdir(RUNTIME) !== true &&
		    fs.access(RUNTIME) !== true)
			return { ok: false, error: '无法创建 MyUpdate 运行目录：' + (fs.error() || '未知文件系统错误') };
		if (fs.chmod(RUNTIME, 0o700) !== true)
			return { ok: false, error: '无法设置 MyUpdate 运行目录权限：' + (fs.error() || '未知文件系统错误') };

		stage = '读取任务状态';
		let status = read_status();
		if (action == 'upgrade' && status.image_ready !== true)
			return { ok: false, error: '没有通过验证并准备刷入的固件，请先检查更新或手动上传' };
		stage = '检查升级进程';
		let current_pid = trim(fs.readfile(RUNTIME + '/task.pid') || '');
		if (status.state == 'upgrading' && process_is_upgrade_process(current_pid))
			return { ok: false, error: '升级任务仍在执行 sysupgrade，不能启动新的任务' };

		stage = '检查任务锁';
		let active = fs.access(LOCK) === true;
		if (active) {
			let active_action = trim(fs.readfile(RUNTIME + '/task-action') || status.action || '');
			if (active_action == 'upgrade' || status.action == 'upgrade' || status.state == 'upgrading')
				return { ok: false, error: '升级任务正在执行，不能中断或替换升级任务' };
			return { ok: false, error: '已有任务正在执行（' + (active_action || '启动中') + '），请等待完成或使用“停止任务”后再操作' };
		}

		// Requests remain queued while procd is respawning the scheduler.
		// The supervised scheduler consumes them after it returns.
		// Do not replace a request that has already been accepted into the queue.
		stage = '检查任务队列';
		let queued_action = trim(fs.readfile(REQUEST + '/action') || '');
		if (queued_action != '')
			return { ok: false, error: '已有任务（' + queued_action + '）正在排队，请等待后台服务接管或先停止任务' };


		// mkdtemp() is provided by the target Ucode fs module. It creates a
		// unique directory atomically; set its mode explicitly because mkdir()
		// does not accept a mode argument in this API.
		stage = '创建唯一任务请求目录';
		temp_dir = fs.mkdtemp(RUNTIME + '/request.XXXXXX');
		if (temp_dir == null)
			return { ok: false, error: '无法创建任务请求目录：' + (fs.error() || '未知文件系统错误') };
		if (fs.chmod(temp_dir, 0o700) !== true)
			error = '无法设置任务请求目录权限：' + (fs.error() || '未知文件系统错误');

		if (error == null && tag != null && tag != '' && (fs.writefile(temp_dir + '/tag', tag + '\n') == null || fs.chmod(temp_dir + '/tag', 0o600) !== true))
			error = '无法保存所选 Release Tag：' + (fs.error() || '未知文件系统错误');
		if (error == null && action == 'upgrade') {
			if (fs.writefile(temp_dir + '/keep_config', (keep_config ? '1' : '0') + '\n') == null ||
			    fs.writefile(temp_dir + '/keep_plugin', (keep_plugin ? '1' : '0') + '\n') == null ||
			    fs.chmod(temp_dir + '/keep_config', 0o600) !== true ||
			    fs.chmod(temp_dir + '/keep_plugin', 0o600) !== true)
				error = '无法保存固件保留选项：' + (fs.error() || '未知文件系统错误');
		}
		stage = '写入任务请求';
		action_file = temp_dir + '/action';
		if (error == null && fs.writefile(action_file, action + '\n') == null)
			error = '无法写入任务请求：' + (fs.error() || '未知文件系统错误');
		else if (error == null && fs.chmod(action_file, 0o600) !== true)
			error = '无法设置任务请求权限：' + (fs.error() || '未知文件系统错误');
		else if (error == null) {
			stage = '原子发布任务请求';
			if (fs.rename(temp_dir, REQUEST) !== true)
				error = '任务队列已被占用或无法发布请求：' + (fs.error() || '未知文件系统错误');
		}
		if (error == null) {
			temp_dir = null;
			action_file = null;
			return { ok: true, queued: true, message: '任务请求已排队，后台服务将在数秒内执行' };
		}
	}
	catch (e) {
		error = '提交任务请求时发生 Ucode 异常（阶段：' + stage + '）：' + e;
	}

	cleanup_task_request(temp_dir, action_file);
	return { ok: false, error: error || '提交任务请求失败' };
}
return { myupdate: {
	get_status: { call: function() { return read_status(); } },
	get_config: { call: function() { return get_config(); } },
	get_releases: { call: function() { return get_releases(); } },
	list_keep_paths: { args: { path: 'String' }, call: function(request) { return list_keep_paths(request.args.path); } },
	stage_token: { args: { token: 'String' }, call: function(request) { return stage_token(request.args); } },
	apply_pending_token: { call: function() { return apply_pending_token(); } },
	test_proxy: { args: { proxy_url: 'String' }, call: function(request) { return test_proxy(request.args); } },
	start_check: { call: function() { return start_task('check'); } },
	start_download: { args: { tag: 'String' }, call: function(request) { return start_task('download', request.args.tag); } },
	start_upload: { call: function() { return start_task('upload'); } },
	start_upgrade: { args: { keep_config: 'Boolean', keep_plugin: 'Boolean' }, call: function(request) {
		return start_task('upgrade', null, request.args.keep_config, request.args.keep_plugin);
	} },
	start_reset: { call: function() { return start_task('reset'); } },
	stop_task: { call: function() { return stop_task(); } }
} };
