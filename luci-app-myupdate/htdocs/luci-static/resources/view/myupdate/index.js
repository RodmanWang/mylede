'use strict';
'require view';
'require form';
'require rpc';
'require ui';
'require poll';
'require uci';

var callStatus = rpc.declare({ object: 'myupdate', method: 'get_status' });
var callConfig = rpc.declare({ object: 'myupdate', method: 'get_config' });
var callListKeepPaths = rpc.declare({ object: 'myupdate', method: 'list_keep_paths', params: [ 'path' ] });
var callStageToken = rpc.declare({ object: 'myupdate', method: 'stage_token', params: [ 'token' ] });
var callApplyToken = rpc.declare({ object: 'myupdate', method: 'apply_pending_token' });
var callTestProxy = rpc.declare({ object: 'myupdate', method: 'test_proxy', params: [ 'proxy_url' ] });
var callCheck = rpc.declare({ object: 'myupdate', method: 'start_check' });
var callListReleases = rpc.declare({ object: 'myupdate', method: 'get_releases' });
var callDownload = rpc.declare({ object: 'myupdate', method: 'start_download', params: [ 'tag' ] });
var callUpload = rpc.declare({ object: 'myupdate', method: 'start_upload' });
var callUpgrade = rpc.declare({ object: 'myupdate', method: 'start_upgrade' });
var callReset = rpc.declare({ object: 'myupdate', method: 'start_reset' });
var callStop = rpc.declare({ object: 'myupdate', method: 'stop_task' });

function formatBytes(value) {
	var n = Number(value || 0);
	if (n >= 1073741824) return (n / 1073741824).toFixed(2) + ' GiB';
	if (n >= 1048576) return (n / 1048576).toFixed(1) + ' MiB';
	if (n >= 1024) return (n / 1024).toFixed(0) + ' KiB';
	return n + ' B';
}

function showStatus(node, s, progressFill, progressLabel, progressPanel, actionPanel, pending) {
	var state = s.state || 'idle';
	var current = s.current_version ? '当前版本：' + s.current_version : '';
	var latest = s.latest_version ? '最新版本：' + s.latest_version : '';
	var details = [ current, latest ].filter(Boolean).join('　');
	node.textContent = (s.message || '尚未检测更新') + (details ? '　｜　' + details : '');
	node.className = 'myupdate-status-message state-' + state;
	var busy = pending || s.busy === true || state == 'queued' ||
		[ 'running', 'downloading', 'verifying', 'upgrading', 'resetting' ].indexOf(state) >= 0;
	if (actionPanel) {
		var actionButtons = actionPanel.querySelectorAll('.myupdate-action-check, .myupdate-action-upload, .myupdate-action-reset');
		for (var i = 0; i < actionButtons.length; i++) {
			actionButtons[i].disabled = !!busy || actionButtons[i].getAttribute('data-proxy-blocked') == '1';
		}
		var upgradeButton = actionPanel.querySelector('.myupdate-action-upgrade');
		if (upgradeButton) { upgradeButton.style.display = s.image_ready === true ? '' : 'none'; upgradeButton.disabled = !!busy || s.image_ready !== true; }
		var stopButton = actionPanel.querySelector('.myupdate-action-stop');
		if (stopButton) {
			var stoppable = s.busy === true || state == 'queued' ||
				[ 'running', 'downloading', 'verifying' ].indexOf(state) >= 0;
			stopButton.disabled = !stoppable || state == 'upgrading';
		}
	}
	var flashOverlay = document.getElementById('myupdate-flash-overlay');
	if (flashOverlay) {
		var flashing = state == 'upgrading';
		var wasVisible = flashOverlay.style.display != 'none';
		flashOverlay.style.display = flashing ? 'flex' : 'none';
		if (flashing && !wasVisible)
			flashOverlay.focus();
	}
	var downloading = state == 'downloading';
	progressPanel.style.display = downloading ? '' : 'none';
	if (downloading) {
		var percent = Math.max(0, Math.min(99, Number(s.download_percent || 0)));
		progressFill.style.width = percent + '%';
		var phase = s.download_phase == 'probing' ? '正在探测下载服务器能力…　' : '';
		progressLabel.textContent = phase + percent + '%　' + formatBytes(s.downloaded_bytes) + ' / ' + formatBytes(s.total_bytes);
	}
}

function reportTaskStart(promise, fallback, notify) {
	return promise.then(function(result) {
		if (!result || !result.ok)
			notify(result && result.error ? result.error : fallback, 'error');
		return result;
	}).catch(function(error) {
		var message = error && error.message ? error.message : String(error || fallback);
		notify(message, 'error');
		return { ok: false, error: message };
	});
}

return view.extend({
	load: function() {
		return Promise.all([ callConfig(), callStatus() ]);
	},
	render: function(data) {
		var cfg = data[0] || {}, status = data[1] || {};
		var m = new form.Map('myupdate');
		var s = m.section(form.NamedSection, 'main', 'myupdate');
		var proxyEnabledStaged = cfg.proxy_enabled == '1';
		var proxyUrlStaged = cfg.proxy_url || '';
		var originalMapSave = m.save;
		var restoreAfterSave = null;
		m.save = function() {
			return Promise.resolve(originalMapSave.apply(this, arguments)).then(function(result) {
				if (restoreAfterSave) restoreAfterSave();
				return result;
			});
		};
		s.addremove = false;

		// Hidden native UCI options keep proxy settings in LuCI's Save / Apply transaction.
		var proxyEnabledOption = s.option(form.Value, 'proxy_enabled', '_proxy_enabled');
		proxyEnabledOption.cfgvalue = function() { return cfg.proxy_enabled || '0'; };
		proxyEnabledOption.formvalue = function() { return proxyEnabledStaged ? '1' : '0'; };
		proxyEnabledOption.renderWidget = function() { return E('input', { type: 'hidden', 'class': 'myupdate-proxy-uci-field' }); };
		var proxyUrlOption = s.option(form.Value, 'proxy_url', '_proxy_url');
		proxyUrlOption.cfgvalue = function() { return cfg.proxy_url || ''; };
		proxyUrlOption.formvalue = function() { return proxyEnabledStaged ? proxyUrlStaged : ''; };
		proxyUrlOption.validate = function(section_id, value) {
			if (!proxyEnabledStaged || !value) return true;
			var match = value.match(/^(socks5|http):\/\/[^\s\/@:]+:[^\s\/@]+@(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+):([0-9]{1,5})$/);
			var port = match ? Number(match[3]) : 0;
			return match && port >= 1 && port <= 65535 ? true : _('代理地址格式错误，请使用 socks5://user:pass@ip:port 或 http://user:pass@ip:port');
		};
		proxyUrlOption.renderWidget = function() { return E('input', { type: 'hidden', 'class': 'myupdate-proxy-uci-field' }); };

		var proxyPanelForLayout = null;
		function addSettingsHeading(id, title, description) {
			var heading = s.option(form.DummyValue, id, title);
			heading.cfgvalue = function() { return ''; };
			heading.renderWidget = function() {
				var titleNode = E('h3', {}, title);
				var headingCopy = E('div', { 'class': 'myupdate-heading-copy' }, [
					titleNode,
					E('p', {}, description)
				]);
				var topChildren = [ headingCopy ];
				var proxyPanel = null;
				if (id == '_heading_verify') {
					var proxyEnabled = E('input', { type: 'checkbox', 'aria-label': _('使用代理') });
					proxyEnabled.checked = proxyEnabledStaged;
					var proxyInput = E('input', {
						type: 'password', autocomplete: 'off', spellcheck: 'false',
						'class': 'myupdate-proxy-input',
						placeholder: 'socks5://user:pass@ip:port'
					});
					proxyInput.value = proxyUrlStaged;
					proxyInput.style.paddingRight = '42px';
					var proxyInputShell = E('div', { 'class': 'myupdate-proxy-input-shell' }, [ proxyInput ]);
					var proxyReveal = E('button', {
						type: 'button', 'class': 'myupdate-pubkey-reveal myupdate-proxy-reveal',
						title: _('显示代理地址'), 'aria-label': _('显示代理地址'),
						click: function() {
							var visible = proxyInput.dataset.proxyVisible == '1';
							proxyInput.dataset.proxyVisible = visible ? '0' : '1';
							proxyInput.type = visible ? 'password' : 'text';
							proxyReveal.textContent = '✱';
							proxyReveal.title = visible ? _('显示代理地址') : _('隐藏代理地址');
							proxyReveal.setAttribute('aria-label', proxyReveal.title);
							proxyInput.focus();
						}
					}, '✱');
					proxyInputShell.appendChild(proxyReveal);
					var proxyFields = E('div', { 'class': 'myupdate-proxy-fields', style: proxyEnabled.checked ? '' : 'display:none' }, [
						E('div', { 'class': 'myupdate-proxy-entry' }, [
							proxyInputShell,
							E('button', { type: 'button', 'class': 'btn cbi-button cbi-button-action myupdate-proxy-test',
								click: function() {
									var value = (proxyInput.value || '').trim();
									if (!proxyEnabled.checked) {
										notify(_('请先勾选“使用代理”。'), 'error');
										return;
									}
									if (!/^(socks5|http):\/\/[^\s\/@:]+:[^\s\/@]+@(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+):[0-9]{1,5}$/.test(value)) {
										notify(_('代理地址格式错误，请按提示填写。'), 'error');
										return;
									}
									var button = this;
									button.disabled = true;
									callTestProxy(value).then(function(result) {
										if (!result || !result.ok)
											throw new Error(result && result.error ? result.error : _('代理连接测试失败'));
						proxyUrlStaged = value;
						return { ok: true };
					}).then(function() {
						proxyReadyNow = true;
										syncProxyActionGate();
										notify(_('代理连接成功；请点击“保存并应用”保存设置。'), 'success');
									}).catch(function(error) {
										notify(error && error.message ? error.message : String(error), 'error');
									}).then(function() { button.disabled = false; });
								}
							}, _('测试连接'))
						])
					]);
					var proxyHint = E('p', { 'class': 'myupdate-proxy-hint', style: proxyEnabled.checked ? '' : 'display:none' }, _('如直连效果不佳，可设置代理服务器进行连接。代理地址格式：[socks5|http]://user:pass@ip:port'));
					proxyInput.addEventListener('input', function() {
						proxyUrlStaged = (proxyInput.value || '').trim();
						proxyReadyNow = false;
						syncProxyActionGate();
					});
					proxyInput.addEventListener('change', function() {
						proxyUrlStaged = (proxyInput.value || '').trim();
					});
					proxyEnabled.addEventListener('change', function() {
						proxyEnabledStaged = proxyEnabled.checked;
						proxyEnabledNow = proxyEnabledStaged;
						proxyReadyNow = !proxyEnabledStaged;
						syncProxyActionGate();
						proxyFields.style.display = proxyEnabledStaged ? '' : 'none';
						proxyHint.style.display = proxyEnabledStaged ? '' : 'none';
						notify(_('代理设置尚未保存；请点击“保存并应用”生效。'), 'info');
					});
					proxyPanel = E('div', { 'class': 'myupdate-proxy-panel' }, [
						E('label', { 'class': 'myupdate-proxy-toggle' }, [ proxyEnabled, E('span', {}, _('使用代理')) ]),
						proxyFields,
						proxyHint
					]);
					proxyPanelForLayout = proxyPanel;
				}
				return E('div', { 'class': 'myupdate-settings-heading' }, [
					E('div', { 'class': 'myupdate-heading-top' }, topChildren)
				]);
			};
		}

		var uploadProgressText = document.createTextNode('');
		var manualUploadPending = false;
		var manualFlashPrompted = false;
		var actionPending = false;
		var uploadInProgress = false;
		var notify = function(message, type) {
			if (type == 'error' || type == 'success') {
				statusText.textContent = message;
				statusText.className = 'myupdate-status-message state-' + (type == 'error' ? 'error' : 'checked');
			}
		};
		var proxyActionRoot = null;
		var proxyEnabledNow = cfg.proxy_enabled == '1';
		var proxyReadyNow = !proxyEnabledNow;
		function syncProxyActionGate() {
			// Do not gate the action row on a transient proxy probe state.
			// The backend reports connection errors when an operation actually runs.
			if (!proxyActionRoot) return;
			var buttons = proxyActionRoot.querySelectorAll('.myupdate-action-check, .myupdate-action-upload');
			for (var i = 0; i < buttons.length; i++) {
				buttons[i].removeAttribute('data-proxy-blocked');
				buttons[i].title = '';
				if (buttons[i].dataset.proxyDisabledByGate == '1') {
					buttons[i].disabled = false;
					delete buttons[i].dataset.proxyDisabledByGate;
				}
			}
		}
		addSettingsHeading('_heading_repo', _('仓库设置'), _('填写 GitHub 仓库地址；公开仓库无需 Token，私有仓库才需要访问令牌。'));
		var repo = s.option(form.Value, 'repo_url', _('GitHub 仓库地址'));
		repo.placeholder = 'https://github.com/OWNER/REPO';
		repo.description = _('HTTPS 地址，例如 github.com/OWNER/REPO。');
		repo.optional = true;
		repo.rmempty = true;
		repo.cfgvalue = function() {
			return cfg.repo_url || '';
		};
		var originalRepoRender = repo.renderWidget;
		repo.renderWidget = function() {
			var inputWidget = originalRepoRender.apply(this, arguments);
			return E('div', { 'class': 'myupdate-repo-input' }, [ inputWidget ]);
		};

		var visibility = s.option(form.ListValue, 'repo_visibility', _('仓库可见性'));
		visibility.value('public', _('公开'));
		visibility.value('private', _('私有'));
		visibility.default = 'public';
		visibility.cfgvalue = function() { return cfg.repo_visibility || 'public'; };
		var originalVisibilityRender = visibility.renderWidget;
		visibility.renderWidget = function() { return E('div', { 'class': 'myupdate-field-visibility' }, [ originalVisibilityRender.apply(this, arguments) ]); };

		var token = s.option(form.Value, '_github_token', _('GitHub Token'));
		token.password = true;
		token.rmempty = true;
		token.optional = true;
		token.depends('repo_visibility', 'private');
		// Keep the existing field layout; LuCI hides this row for public repositories.
		token.placeholder = cfg.token_configured ? _('已配置；留空则保持当前 Token') : _('私有仓库必填');
		token.description = _('私有仓库需填写 Token，建议仅授予该 Token 对目标仓库的只读权限。');
		token.cfgvalue = function() { return ''; };
		var originalTokenRender = token.renderWidget;
		token.renderWidget = function() {
			var inputWidget = originalTokenRender.apply(this, arguments);
			var tokenInput = inputWidget.tagName == 'INPUT' ? inputWidget :
				(inputWidget.querySelector ? inputWidget.querySelector('input') : null);
			// Keep exactly one reveal control: remove any button supplied by a
			// LuCI/theme password widget before adding our unified star button.
			if (inputWidget.querySelectorAll) {
				var existingRevealButtons = inputWidget.querySelectorAll('button');
				for (var i = existingRevealButtons.length - 1; i >= 0; i--)
					existingRevealButtons[i].remove();
			}
			var tokenShell = E('div', { 'class': 'myupdate-token-input-shell' }, [ inputWidget ]);
			if (tokenInput) {
				tokenInput.style.paddingRight = '42px';
				tokenInput.setAttribute('aria-label', _('GitHub Token（已隐藏）'));
				var tokenReveal = E('button', {
					type: 'button',
					'class': 'myupdate-pubkey-reveal',
					title: _('显示 GitHub Token'),
					'aria-label': _('显示 GitHub Token'),
					click: function() {
						var visible = tokenInput.dataset.tokenVisible == '1';
						tokenInput.dataset.tokenVisible = visible ? '0' : '1';
						tokenInput.type = visible ? 'password' : 'text';
						tokenReveal.textContent = '✱';
						tokenReveal.title = visible ? _('显示 GitHub Token') : _('隐藏 GitHub Token');
						tokenReveal.setAttribute('aria-label', tokenReveal.title);
						tokenInput.setAttribute('aria-label', visible ? _('GitHub Token（已隐藏）') : _('GitHub Token（已显示）'));
						tokenInput.focus();
					}
				}, '✱');
				tokenShell.appendChild(tokenReveal);
			}
			return E('div', { 'class': 'myupdate-field-token' }, [ tokenShell ]);
		};
		token.write = function(section_id, value) {
			if (!value) return uci.unset('myupdate', section_id, '_token_pending');
			return callStageToken(value).then(function(result) {
				if (!result || !result.ok) throw new Error(result && result.error ? result.error : _('GitHub Token 暂存失败'));
				return uci.set('myupdate', section_id, '_token_pending', '1');
			});
		};

		var mode = s.option(form.ListValue, 'upgrade_mode', _('升级模式'));
		mode.value('manual', _('手动'));
		mode.value('notify', _('定时提醒'));
		mode.value('auto', _('自动升级'));
		mode.default = 'manual';
		mode.description = _('手动不执行定时任务；定时提醒每天检查一次；自动升级每天检查、下载、验证并在设定时间升级。');
		var originalModeRender = mode.renderWidget;
		mode.renderWidget = function() { return E('div', { 'class': 'myupdate-field-mode' }, [ originalModeRender.apply(this, arguments) ]); };

		var autoTime = s.option(form.Value, 'auto_upgrade_time', _('升级时间'));
		autoTime.default = '03:30';
		autoTime.datatype = 'time';
		autoTime.description = _('路由器本地时间；仅自动升级模式生效，每天执行一次。');
		var originalAutoTimeRender = autoTime.renderWidget;
		autoTime.renderWidget = function() { return E('div', { 'class': 'myupdate-field-time' }, [ originalAutoTimeRender.apply(this, arguments) ]); };

		addSettingsHeading('_heading_verify', _('签名验证'), _('私库固件验证 Minisign 签名、设备兼容性和 SHA256；普通 OpenWrt 固件由设备原生 sysupgrade -T 检查兼容性。'));
		var pubkey = s.option(form.TextValue, 'minisign_public_key', _('Minisign 公钥'));
		pubkey.rows = 2;
		pubkey.monospace = true;
		pubkey.optional = true;
		pubkey.rmempty = true;
		pubkey.description = _('粘贴 Minisign 公钥；两行格式可点“识别并转换”。公钥默认隐藏，点击输入框右上角的星号可显示或隐藏。');
		var convertKey = E('button', {
			'class': 'btn cbi-button cbi-button-action',
			click: function() {
				var widget = pubkey.getUIElement('main');
				if (!widget) {
					notify(_('找不到公钥输入框，请刷新页面后重试。'), 'error');
					return;
				}
				var raw = (widget.getValue() || '').trim();
				var lines = raw.split(/\r?\n/).map(function(line) { return line.trim(); }).filter(Boolean);
				var candidates = lines.filter(function(line) { return /^RW/.test(line); });
				if (lines.length == 1 && /^RW[A-Za-z0-9+\/]{54}$/.test(lines[0])) {
					notify(_('当前公钥已经是正确的 Base64 格式，无需转换。'), 'info');
					return;
				}
				if (candidates.length != 1 || !/^RW[A-Za-z0-9+\/]{54}$/.test(candidates[0])) {
					notify(_('无法识别公钥格式。请粘贴 minisign.pub 的完整两行内容，或直接填写以 RW 开头的 56 位 Base64 公钥主体。'), 'error');
					return;
				}
				widget.setValue(candidates[0]);
				var inputNode = widget.node || widget;
				if (inputNode && inputNode.dispatchEvent)
					inputNode.dispatchEvent(new Event('change', { bubbles: true }));
				notify(_('公钥已转换并自动填入。请检查内容后点击“保存并应用”。'), 'info');
			}
		}, _('识别并转换'));

		addSettingsHeading('_heading_backup', _('配置保留'), _('选择升级后需要恢复的文件或目录；请只添加确实需要跨版本保留的数据。'));
		var initialKeepPathValues = (cfg.custom_keep_paths || []).slice();
		var keepPathValues = initialKeepPathValues.slice();
		var keepPaths = s.option(form.DynamicList, 'custom_keep_paths', _('自定义文件保留路径'));
		keepPaths.optional = true;
		keepPaths.rmempty = true;
		// Keep the original UCI value immutable for LuCI's dirty-state comparison.
		// formvalue() below returns the staged value, while cfgvalue() must keep
		// returning the value loaded when the page was rendered.
		keepPaths.cfgvalue = function() { return initialKeepPathValues.slice(); };
		keepPaths.formvalue = function() { return keepPathValues.slice(); };
		keepPaths.validate = function(section_id, values) {
			var paths = Array.isArray(values) ? values : keepPathValues;
			for (var i = 0; i < paths.length; i++) {
				var path = String(paths[i] || '').trim();
				if (!/^\/[A-Za-z0-9._\/@+-]+$/.test(path) || path == '/' || /(^|\/)\.\.?($|\/)/.test(path))
					return _('路径格式无效：请填写已存在的绝对文件或目录路径。');
				if (/^\/(proc|sys|dev|tmp|rom|overlay)(\/|$)/.test(path))
					return _('不能保留系统虚拟目录或临时目录中的路径。');
			}
			return true;
		};
		keepPaths.description = _('手动输入绝对路径或浏览选择；📁 为目录、📄 为文件，悬停标签查看完整路径。增删后统一点击底部“保存并应用”。');
		keepPaths.renderWidget = function(section_id) {
			var input = E('textarea', { 'class': 'myupdate-path-batch-input', 'placeholder': _('输入绝对路径，可每行一条，可用逗号隔离连续输入'), 'rows': '2' });
			var chipsHeading = E('div', { 'class': 'myupdate-path-chips-heading' }, _('已添加保留项'));
			var chips = E('div', { 'class': 'myupdate-path-chips' });
			var message = E('div', { 'class': 'myupdate-path-hint', 'aria-live': 'polite' });
			var keepPathTypes = {};
			var browserToggle = E('button', { 'type': 'button', 'class': 'btn cbi-button myupdate-browser-toggle' }, _('浏览设备文件…'));
			var browserPanel = E('div', { 'class': 'myupdate-file-browser', style: 'display:none' });
			var browserPath = E('div', { 'class': 'myupdate-browser-path' }, '/');
			var browserList = E('div', { 'class': 'myupdate-browser-list' });
			var browserHint = E('div', { 'class': 'myupdate-browser-hint', 'aria-live': 'polite' });
			var currentPath = '/', browserLoaded = false, browserBusy = false;

			function stageKeepPaths(paths, successMessage) {
				keepPathValues = paths.slice();
				renderChips();
				refreshKeepPathTypes();
				message.textContent = successMessage || _('路径修改已暂存；点击“保存并应用”后才会写入配置。');
			}

			function renderChips() {
				while (chips.firstChild) chips.removeChild(chips.firstChild);
				keepPathValues.forEach(function(path) {
					var icon = keepPathTypes[path] == 'directory' ? '📁' : '📄';
					var remove = E('button', {
						'type': 'button',
						'class': 'btn cbi-button myupdate-path-chip-remove',
						'aria-label': _('删除 ') + path,
						'data-keep-path': path,
					}, '×');
					chips.appendChild(E('span', { 'class': 'myupdate-path-chip', 'title': path }, [
						E('span', { 'class': 'myupdate-path-chip-icon', 'aria-hidden': 'true' }, icon),
						E('span', { 'class': 'myupdate-path-chip-text' }, path.substring(path.lastIndexOf('/') + 1) || path),
						remove
					]));
				});
			}

			function refreshKeepPathTypes() {
				var parents = [];
				keepPathValues.forEach(function(path) {
					if (keepPathTypes[path]) return;
					var slash = path.lastIndexOf('/');
					var parent = slash <= 0 ? '/' : path.substring(0, slash);
					if (parents.indexOf(parent) < 0) parents.push(parent);
				});
				parents.forEach(function(parent) {
					callListKeepPaths(parent).then(function(result) {
						if (!result || !result.ok) return;
						(result.entries || []).forEach(function(entry) {
							keepPathTypes[entry.path] = entry.type;
						});
						renderChips();
					}).catch(function() {});
				});
			}
			// Capture the click on the chip container instead of relying on LuCI's
			// dynamically-created button event binding.
			chips.addEventListener('click', function(ev) {
				var chip = ev.target;
				while (chip && chip != chips && !(chip.classList && chip.classList.contains('myupdate-path-chip')))
					chip = chip.parentNode;
				if (!chip || chip == chips) return;
				var remove = chip.querySelector('.myupdate-path-chip-remove');
				if (!remove) return;
				var hitRemove = ev.target == remove || remove.contains(ev.target);
				if (!hitRemove) return;
				ev.preventDefault();
				ev.stopPropagation();
				var path = remove.getAttribute('data-keep-path');
				if (!path || keepPathValues.indexOf(path) < 0) return;
				var next = keepPathValues.filter(function(item) { return item != path; });
				stageKeepPaths(next, _('已删除路径；点击“保存并应用”后生效。'));
			}, true);
			function allowedPath(path) {
				return /^\/[A-Za-z0-9._\/@+-]+$/.test(path) && path != '/' &&
					!/(^|\/)\.\.?($|\/)/.test(path) &&
					!/^\/(proc|sys|dev|tmp|rom|overlay)(\/|$)/.test(path);
			}
			function addPaths(raw) {
				var items = String(raw || '').split(/[\n,，]+/).map(function(v) { return v.trim(); }).filter(Boolean);
				var next = keepPathValues.slice(), added = 0, invalid = [];
				items.forEach(function(path) {
					if (!allowedPath(path)) { invalid.push(path); return; }
					if (next.indexOf(path) < 0) { next.push(path); added++; }
				});
				if (invalid.length) {
					message.textContent = _('以下路径格式无效或不允许保留：') + ' ' + invalid.join(', ');
					return;
				}
				if (!added) {
					message.textContent = _('没有新增路径（可能已存在或输入为空）。');
					return;
				}
				stageKeepPaths(next, _('已暂存新增 ') + added + _(' 个路径；点击“保存并应用”后生效。'));
				input.value = '';
			}
			function renderBrowser(entries, truncated) {
				while (browserList.firstChild) browserList.removeChild(browserList.firstChild);
				if (!entries || !entries.length) {
					browserList.appendChild(E('div', { 'class': 'myupdate-browser-empty' }, _('此目录没有可浏览的普通文件或目录。')));
					return;
				}
				entries.forEach(function(entry) {
					var nameNode = entry.type == 'directory' && entry.can_open ?
						E('button', { 'type': 'button', 'class': 'myupdate-browser-name myupdate-browser-directory',
							click: function(ev) {
								ev.preventDefault();
								ev.stopPropagation();
								browserPanel.style.display = '';
								browserToggle.textContent = _('收起文件浏览器');
								loadDirectory(entry.path);
							} }, [
							E('span', { 'class': 'myupdate-browser-icon', 'aria-hidden': 'true' }, '📁'),
							E('span', {}, entry.name)
						]) :
						E('span', { 'class': 'myupdate-browser-name' }, [
							E('span', { 'class': 'myupdate-browser-icon', 'aria-hidden': 'true' }, entry.type == 'directory' ? '📁' : (entry.type == 'symlink' ? '🔗' : '📄')),
							E('span', {}, entry.name)
						]);
					var add = entry.can_add ?
						E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-add myupdate-browser-add',
							click: function() { addPaths(entry.path); } }, _('添加')) :
						E('span', { 'class': 'myupdate-browser-restricted' }, entry.type == 'symlink' ? _('符号链接不可添加') : _('不可添加'));
					browserList.appendChild(E('div', { 'class': 'myupdate-browser-entry' }, [ nameNode, add ]));
				});
				if (truncated) browserHint.textContent = _('目录项目较多，仅显示前 300 项；可进入子目录继续选择。');
			}
			function loadDirectory(path) {
				if (browserBusy) return;
				browserPanel.style.display = '';
				browserToggle.textContent = _('收起文件浏览器');
				browserBusy = true;
				browserPath.textContent = path;
				browserList.textContent = _('正在读取目录…');
				browserHint.textContent = '';
				callListKeepPaths(path).then(function(result) {
					if (!result || !result.ok) throw new Error(result && result.error ? result.error : _('无法读取该目录。'));
					currentPath = result.path;
					browserPath.textContent = currentPath;
					browserLoaded = true;
					renderBrowser(result.entries || [], result.truncated);
				}).catch(function(error) {
					browserList.textContent = '';
					browserHint.textContent = error && error.message ? error.message : String(error);
				}).then(function() { browserBusy = false; });
			}
			var upButton = E('button', { 'type': 'button', 'class': 'btn cbi-button myupdate-browser-up',
				click: function() {
					if (currentPath == '/') return;
					loadDirectory(currentPath.substring(0, currentPath.lastIndexOf('/')) || '/');
				} }, _('上一级'));
			browserPanel.addEventListener('click', function(ev) { ev.stopPropagation(); });
			function closeBrowser() {
				browserPanel.style.display = 'none';
				browserToggle.textContent = _('浏览设备文件…');
				document.removeEventListener('click', onOutsideBrowserClick);
			}
			function onOutsideBrowserClick(ev) {
				if (!browserPanel.contains(ev.target) && !browserToggle.contains(ev.target))
					closeBrowser();
			}
			browserToggle.addEventListener('click', function() {
				var opening = browserPanel.style.display == 'none';
				if (!opening) { closeBrowser(); return; }
				browserPanel.style.display = '';
				browserToggle.textContent = _('收起文件浏览器');
				document.addEventListener('click', onOutsideBrowserClick);
				if (!browserLoaded) loadDirectory('/');
			});
			var addButton = E('button', { 'type': 'button', 'class': 'btn cbi-button cbi-button-add myupdate-path-manual-add',
				click: function() { addPaths(input.value); } }, _('添加'));
			input.addEventListener('keydown', function(ev) {
				if ((ev.ctrlKey || ev.metaKey) && ev.key == 'Enter') { ev.preventDefault(); addPaths(input.value); }
			});
			browserPanel.appendChild(E('div', { 'class': 'myupdate-browser-toolbar' }, [ upButton, browserPath ]));
			browserPanel.appendChild(browserList);
			browserPanel.appendChild(browserHint);
			renderChips();
			var leftPane = E('div', { 'class': 'myupdate-path-left' }, [
				E('div', { 'class': 'myupdate-path-left-heading' }, _('自定义文件保留路径')),
				E('div', { 'class': 'myupdate-path-entry-row' }, [ input, addButton ]),
				browserToggle,
				browserPanel
			]);
			var rightPane = E('div', { 'class': 'myupdate-path-right' }, [
				chipsHeading,
				chips,
				message
			]);
			var editor = E('div', { 'class': 'myupdate-path-editor' }, [ leftPane, rightPane ]);
			refreshKeepPathTypes();
			return editor;
		};

		var statusText = E('div', { id: 'myupdate-status', 'class': 'myupdate-status-message' });
		var progressFill = E('div', { 'class': 'myupdate-progress-fill' });
		var progressLabel = E('div', { 'class': 'myupdate-progress-label' }, '0%');
		var progressPanel = E('div', { 'class': 'myupdate-progress', style: 'display:none' }, [
			E('div', { 'class': 'myupdate-progress-track' }, [ progressFill ]),
			progressLabel
		]);
		var flashOverlay = E('div', {
			id: 'myupdate-flash-overlay',
			'class': 'myupdate-flash-overlay',
			role: 'dialog',
			'aria-modal': 'true',
			'aria-labelledby': 'myupdate-flash-title',
			'tabindex': '-1',
			style: 'display:none'
		}, [
			E('div', { 'class': 'myupdate-flash-dialog' }, [
				E('div', { 'class': 'myupdate-flash-spinner', 'aria-hidden': 'true' }),
				E('h2', { id: 'myupdate-flash-title' }, _('正在刷写固件')),
				E('p', { 'class': 'myupdate-flash-message', 'aria-live': 'polite' },
					_('系统正在写入新固件，请保持设备供电。刷写完成后设备将自动重启。')),
				E('p', { 'class': 'myupdate-flash-warning' },
					_('刷写期间已锁定当前页面，请勿切换菜单、关闭页面或断开设备电源。'))
			])
		]);
		document.addEventListener('keydown', function(event) {
			var overlay = document.getElementById('myupdate-flash-overlay');
			if (overlay && overlay.style.display != 'none' &&
			    [ 'Tab', 'Enter', ' ', 'Escape' ].indexOf(event.key) >= 0) {
				event.preventDefault();
				event.stopImmediatePropagation();
				overlay.focus();
			}
		}, true);


		function waitForCheckResult(attempt) {
			return callStatus().then(function(st) {
				status = st || {};
				showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, actionPending || uploadInProgress);
				if (status.busy === true && attempt < 90)
					return new Promise(function(resolve) { window.setTimeout(resolve, 1000); }).then(function() { return waitForCheckResult(attempt + 1); });
				if (status.update_available !== true) return status;
				return callListReleases().then(function(reply) {
					if (!reply || !reply.ok || !reply.releases || !reply.releases.length)
						throw new Error(reply && reply.error ? reply.error : _('仓库没有可供选择的有效 Release'));
					var selector = E('select', { 'class': 'myupdate-release-select' });
					reply.releases.forEach(function(release, index) {
						var label = release.name && release.name != release.tag ? release.name + ' (' + release.tag + ')' : release.tag;
						if (index == 0) label += ' (' + _('最新') + ')';
						var option = E('option', { value: release.tag }, label);
						if (index == 0) option.selected = true;
						selector.appendChild(option);
					});
					var content = E('div', { 'class': 'myupdate-release-dialog' }, [
						E('p', {}, _('检测到配置仓库存在可用固件版本。请选择要下载并验证的版本。')),
						E('label', {}, [ _('固件版本'), selector ])
					]);
					ui.showModal(_('发现可用更新'), content, [
						{ text: _('取消'), click: function() { ui.hideModal(); } },
						{ text: _('确定'), class: 'cbi-button cbi-button-positive', click: function() {
							var tag = selector.value;
							ui.hideModal();
							submitTask(function() { return callDownload(tag); }, _('下载并验证任务启动失败'));
						} }
					]);
					return status;
				});
			}).catch(function(error) {
				notify(error && error.message ? error.message : String(error), 'error');
				return status;
			});
		}
		function submitTask(request, fallback) {
			if (actionPending || uploadInProgress || status.busy === true)
				return Promise.resolve({ ok: false, error: _('已有任务正在执行，请等待完成或先停止任务。') });
			actionPending = true;
			showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, true);
			return reportTaskStart(request(), fallback, notify).then(function(result) {
				actionPending = false;
				return callStatus().then(function(st) {
					status = st || {};
					showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, false);
					return result;
				});
			}).catch(function(error) {
				actionPending = false;
				showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, false);
				throw error;
			});
		}
		var statusPanel = E('section', { 'class': 'myupdate-status-panel' }, [
			E('div', { 'class': 'myupdate-status-heading' }, [ statusText ]),
			E('div', { 'class': 'myupdate-status-overview' }, [
				E('div', { 'class': 'myupdate-status-note-text' }, _('标准 OpenWrt 固件按设备原生方式检查兼容性；个人固件可按配置验证 Minisign 签名、设备兼容性和 SHA256。验证通过后可升级，并按配置保留指定文件。')),
				E('div', { 'class': 'myupdate-upload-progress', role: 'status', 'aria-live': 'polite' }, [ uploadProgressText ]),
				E('button', { 'class': 'btn cbi-button cbi-button-negative myupdate-upgrade-button myupdate-action-button myupdate-action-upgrade', style: 'display:none', click: function() {
					if (!confirm(_('确定升级吗？设备将执行保留系统配置和自定义文件的升级并自动重启。'))) return;
					return submitTask(callUpgrade, _('升级任务启动失败，请先下载并验证固件'));
				} }, _('执行升级'))
			]),
			progressPanel,
			E('div', { 'class': 'myupdate-actions' }, [
				E('div', { 'class': 'myupdate-actions-primary' }, [
					E('button', { 'class': 'btn cbi-button cbi-button-action myupdate-action-button myupdate-action-check', click: function() {
						return submitTask(callCheck, _('检查任务启动失败')).then(function(result) {
							if (result && result.ok) return waitForCheckResult(0);
							return result;
						});
					} }, _('检查更新')),
					E('button', { 'class': 'btn cbi-button myupdate-stop-button myupdate-action-button myupdate-action-stop', click: function() {
						return callStop().then(function(result) {
							if (!result || !result.ok)
								notify(result && result.error ? result.error : _('停止任务失败'), 'error');
							else
								notify(result.message || _('已发送停止请求'), 'info');
							return result;
						}).catch(function(error) {
							notify(error && error.message ? error.message : String(error || _('停止任务失败')), 'error');
						});
					} }, _('停止任务')),
					E('button', { 'class': 'btn cbi-button cbi-button-action myupdate-manual-upload-button myupdate-action-button myupdate-action-upload', click: function() {
						if (actionPending || uploadInProgress || status.busy === true)
							return;
					uploadInProgress = true;
						showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, true);
						uploadProgressText.data = _('准备上传固件…');
						manualUploadPending = false;
						manualFlashPrompted = false;
						return callStatus().then(function(st) {
							status = st || {};
							if (status.busy === true)
								throw new Error(_('已有任务正在执行，请等待完成或先停止任务。'));
							return ui.uploadFile('/tmp/myupdate/manual-firmware.bin', uploadProgressText,
								_('上传后将识别私库固件或普通 OpenWrt 兼容固件，并执行对应验证。'));
						}).then(function(reply) {
							manualUploadPending = true;
							uploadProgressText.data = _('固件已上传，验证任务正在提交…');
							notify(_('固件上传完成，正在识别类型并执行相应验证…'), 'info');
							return reportTaskStart(callUpload(), _('手动固件验证任务启动失败'), notify).then(function(result) {
								if (!result || !result.ok) {
									manualUploadPending = false;
									uploadProgressText.data = '';
								}
								return callStatus().then(function(st) {
									status = st || {};
									uploadInProgress = false;
									showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, actionPending);
								});
							});
						}).catch(function(error) {
							manualUploadPending = false;
							uploadInProgress = false;
							uploadProgressText.data = '';
							notify(error && error.message ? error.message : String(error || _('固件上传失败')), 'error');
							return callStatus().then(function(st) {
								status = st || {};
								showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, actionPending);
							});
						});
					} }, _('手动上传')),
					E('button', { 'class': 'btn cbi-button cbi-button-negative myupdate-action-button myupdate-action-reset', click: function() {
						if (!confirm(_('确定恢复出厂设置吗？此操作会清除系统配置和 Overlay 中后来安装的软件包及文件，设备将重启，无法撤销。'))) return;
						return submitTask(callReset, _('恢复出厂设置任务启动失败'));
					} }, _('执行重置')),
					E('div', { 'class': 'myupdate-action-controls' })
				])
			])
		]);
		showStatus(statusText, status, progressFill, progressLabel, progressPanel, statusPanel, actionPending || uploadInProgress);

		// LuCI emits this only after a successful, confirmed UCI Apply.
		if (cfg.token_apply_error)
			notify(cfg.token_apply_error, 'error');
		document.addEventListener('uci-applied', function() {
			callApplyToken().then(function(reply) {
				if (!reply || !reply.ok)
					notify(reply && reply.error ? reply.error : _('GitHub Token 应用失败'), 'error');
			}).catch(function(error) {
				notify(error && error.message ? error.message : String(error), 'error');
			});
		}, { once: true });

		poll.add(function() {
			return callStatus().then(function(st) {
				st = st || {};
				status = st;
				showStatus(statusText, st, progressFill, progressLabel, progressPanel, statusPanel, actionPending || uploadInProgress);
				if (manualUploadPending && st.action == 'upload' && !st.busy &&
				    st.state == 'downloaded' && st.image_ready === true && !manualFlashPrompted) {
					manualFlashPrompted = true;
					ui.showModal(_('固件验证通过'), E('div', {}, [
						E('p', {}, _('固件已通过对应验证，是否立即刷入？')),
						E('p', {}, _('刷入后设备将自动重启，请确保供电稳定。'))
					]), [
						{ text: _('取消'), click: function() { ui.hideModal(); } },
						{ text: _('确定刷入'), class: 'cbi-button cbi-button-negative', click: function() {
							ui.hideModal();
							submitTask(callUpgrade, _('升级任务启动失败'));
						} }
					]);
				}
				if (manualUploadPending && st.action == 'upload' && !st.busy &&
				    [ 'downloaded', 'error', 'current', 'cancelled' ].indexOf(st.state) >= 0) {
					manualUploadPending = false;
					uploadProgressText.data = '';
				}
			});
		}, 3);

			var originalPubkeyRender = pubkey.renderWidget;
			pubkey.renderWidget = function(section_id, option_index, cfgvalue) {
				var inputWidget = originalPubkeyRender.apply(this, arguments);
				var keyInput = inputWidget.tagName == 'TEXTAREA' ? inputWidget :
					(inputWidget.querySelector ? inputWidget.querySelector('textarea') : null);
				var keyShell = E('div', { 'class': 'myupdate-key-input-shell' }, [ inputWidget ]);
				if (keyInput) {
					keyInput.classList.add('myupdate-pubkey-masked');
					keyInput.style.webkitTextSecurity = 'disc';
					keyInput.style.paddingRight = '42px';
					keyInput.setAttribute('aria-label', _('Minisign 公钥（已隐藏）'));
					keyInput.addEventListener('blur', function() {
						var normalized = keyInput.value.replace(/\r?\n$/, '');
						if (normalized != keyInput.value) {
							keyInput.value = normalized;
							keyInput.dispatchEvent(new Event('input', { bubbles: true }));
							keyInput.dispatchEvent(new Event('change', { bubbles: true }));
						}
					});
					var reveal = E('button', {
						type: 'button',
						'class': 'myupdate-pubkey-reveal',
						title: _('显示公钥'),
						'aria-label': _('显示公钥'),
						click: function() {
							var visible = keyInput.dataset.pubkeyVisible == '1';
							keyInput.dataset.pubkeyVisible = visible ? '0' : '1';
							keyInput.style.webkitTextSecurity = visible ? 'disc' : 'none';
							reveal.textContent = '✱';
							reveal.title = visible ? _('显示公钥') : _('隐藏公钥');
							reveal.setAttribute('aria-label', reveal.title);
							keyInput.setAttribute('aria-label', visible ? _('Minisign 公钥（已隐藏）') : _('Minisign 公钥（已显示）'));
							keyInput.focus();
						}
					}, '✱');
					keyShell.appendChild(reveal);
				}
				return E('div', { 'class': 'myupdate-key-input-row' }, [
					E('div', { 'class': 'myupdate-key-input' }, [ keyShell ]),
					E('div', { 'class': 'myupdate-key-convert' }, [ convertKey ])
				]);
			};
		return m.render().then(function(mapNode) {
			// Keep every staged CBI control inside LuCI's original form. Moving
			// rows into a sibling status panel detaches them from form submission.
			proxyActionRoot = mapNode;
			syncProxyActionGate();
			var mapForm = mapNode.tagName == 'FORM' ? mapNode : mapNode.querySelector('form');
			var formContainer = mapForm || mapNode;
			var firstSection = formContainer.querySelector('.cbi-section');
			if (firstSection && firstSection.parentNode == formContainer)
				formContainer.insertBefore(statusPanel, firstSection);
			else
				formContainer.insertBefore(statusPanel, formContainer.firstChild);
			syncProxyActionGate();

			var primaryActions = statusPanel.querySelector('.myupdate-actions-primary');
			var actionControls = statusPanel.querySelector('.myupdate-action-controls');
			var modeRow = mapNode.querySelector('.cbi-value:has(.myupdate-field-mode)');
			var timeRow = mapNode.querySelector('.cbi-value:has(.myupdate-field-time)');
			if (primaryActions && actionControls) {
				[ modeRow, timeRow ].forEach(function(row) {
					if (!row || !formContainer.contains(row)) return;
					row.classList.add('myupdate-inline-control');
					actionControls.appendChild(row);
				});
			}

			restoreAfterSave = function() {
				var refreshedMapNode = document.querySelector('#maincontent .cbi-map');
				if (refreshedMapNode) {
					mapNode = refreshedMapNode;
					mapNode.classList.add('myupdate-page');
				}
				var currentForm = mapNode.tagName == 'FORM' ? mapNode : mapNode.querySelector('form');
				var currentContainer = currentForm || mapNode;
				if (!currentContainer.contains(statusPanel)) {
					var section = currentContainer.querySelector('.cbi-section');
					currentContainer.insertBefore(statusPanel, section || currentContainer.firstChild);
				}
				if (primaryActions && actionControls) {
					var currentMode = mapNode.querySelector('.cbi-value:has(.myupdate-field-mode)');
					var currentTime = mapNode.querySelector('.cbi-value:has(.myupdate-field-time)');
					[ currentMode, currentTime ].forEach(function(row) {
						if (!row) return;
						row.classList.add('myupdate-inline-control');
						if (!actionControls.contains(row)) actionControls.appendChild(row);
					});
				}
				// LuCI may replace CBI rows after saving. Rebuild the custom grid
				// from the current rows instead of retaining stale DOM references.
				var currentRepo = mapNode.querySelector('.cbi-value:has(.myupdate-repo-input)');
				var currentVisibility = mapNode.querySelector('.cbi-value:has(.myupdate-field-visibility)');
				var currentToken = mapNode.querySelector('.cbi-value:has(.myupdate-field-token)');
				if (currentRepo && currentVisibility && currentToken) {
					var verifyRow = Array.prototype.find.call(mapNode.querySelectorAll('.cbi-value'), function(row) {
						var heading = row.querySelector('.myupdate-settings-heading h3');
						return heading && heading.textContent.trim() == _('签名验证');
					});
					var currentProxy = mapNode.querySelector('.myupdate-proxy-panel');
					var grid = mapNode.querySelector('.myupdate-repo-grid');
					if (!grid) {
						grid = E('div', { 'class': 'myupdate-repo-grid' });
						currentRepo.parentNode.insertBefore(grid, currentRepo);
					}
					while (grid.firstChild) grid.removeChild(grid.firstChild);
					[ currentRepo, currentVisibility, currentToken ].forEach(function(row, index) {
						row.classList.add('myupdate-repo-grid-cell');
						row.style.gridColumn = String(index + 1);
						row.style.gridRow = '1';
						grid.appendChild(row);
					});
					if (verifyRow) {
						verifyRow.classList.add('myupdate-verify-grid-cell');
						verifyRow.style.gridColumn = '1';
						verifyRow.style.gridRow = '2';
						grid.appendChild(verifyRow);
					}
					if (currentProxy) {
						currentProxy.classList.add('myupdate-proxy-grid-cell');
						currentProxy.style.gridColumn = '2 / 4';
						currentProxy.style.gridRow = '2';
						grid.appendChild(currentProxy);
					}
					var visibilitySelect = currentVisibility.querySelector('select');
					var description = currentToken.querySelector('.cbi-value-description');
					if (visibilitySelect) {
						var syncVisibility = function() {
							var isPrivate = visibilitySelect.value == 'private';
							currentToken.classList.toggle('myupdate-token-visible', isPrivate);
							currentToken.classList.toggle('myupdate-token-hidden', !isPrivate);
							currentToken.setAttribute('aria-hidden', isPrivate ? 'false' : 'true');
							if (description) description.style.display = isPrivate ? '' : 'none';
						};
						visibilitySelect.onchange = syncVisibility;
						visibilitySelect.oninput = syncVisibility;
						syncVisibility();
					}
				}
			};

			var repoRow = mapNode.querySelector('.cbi-value:has(.myupdate-repo-input)');
			var visibilityRow = mapNode.querySelector('.cbi-value:has(.myupdate-field-visibility)');
			var tokenRow = mapNode.querySelector('.cbi-value:has(.myupdate-field-token)');
			var repoGrid = null;
			var tokenDescription = tokenRow && tokenRow.querySelector('.cbi-value-description');
			if (repoRow && visibilityRow && tokenRow && repoRow.parentNode == visibilityRow.parentNode && repoRow.parentNode == tokenRow.parentNode) {
				repoGrid = E('div', { 'class': 'myupdate-repo-grid' });
				repoRow.parentNode.insertBefore(repoGrid, repoRow);
				[ repoRow, visibilityRow, tokenRow ].forEach(function(row) {
					row.classList.add('myupdate-repo-grid-cell');
					repoGrid.appendChild(row);
				});
				// Keep LuCI descriptions inside their native CBI value rows.
				// This preserves the same title/field alignment used by Minisign.
				repoRow.style.gridColumn = '1';
				repoRow.style.gridRow = '1';
				visibilityRow.style.gridColumn = '2';
				visibilityRow.style.gridRow = '1';
				tokenRow.style.gridColumn = '3';
				tokenRow.style.gridRow = '1';

				// Place verification heading and proxy controls in the second row of
				// the repository grid: verification on the left, proxy under Token.
				var verifyHeadingRow = Array.prototype.find.call(mapNode.querySelectorAll('.cbi-value'), function(row) {
					var heading = row.querySelector('.myupdate-settings-heading h3');
					return heading && heading.textContent.trim() == _('签名验证');
				});
				if (verifyHeadingRow) {
					verifyHeadingRow.classList.add('myupdate-verify-grid-cell');
					verifyHeadingRow.style.gridColumn = '1';
					verifyHeadingRow.style.gridRow = '2';
					repoGrid.appendChild(verifyHeadingRow);
				}
				if (proxyPanelForLayout) {
					proxyPanelForLayout.classList.add('myupdate-proxy-grid-cell');
					proxyPanelForLayout.style.gridColumn = '2 / 4';
					proxyPanelForLayout.style.gridRow = '2';
					repoGrid.appendChild(proxyPanelForLayout);
				}
			}

			var visibilitySelect = mapNode.querySelector('.myupdate-field-visibility select');
			if (visibilitySelect && tokenRow) {
				// Let the grid track define the Token width; force every LuCI CBI
				// wrapper in the field chain to fill that track instead of relying
				// on LuCI's default floated/table-like field sizing.
				var syncTokenVisibility = function() {
					var isPrivate = visibilitySelect.value == 'private';
					tokenRow.classList.toggle('myupdate-token-visible', isPrivate);
					tokenRow.classList.toggle('myupdate-token-hidden', !isPrivate);
					tokenRow.setAttribute('aria-hidden', isPrivate ? 'false' : 'true');
					if (tokenDescription)
						tokenDescription.style.display = isPrivate ? '' : 'none';
				};
				visibilitySelect.addEventListener('change', syncTokenVisibility);
				visibilitySelect.addEventListener('input', syncTokenVisibility);
				syncTokenVisibility();
			}
			var style = E('style', {}, `
				.myupdate-page{max-width:1440px;margin:0 auto;padding-bottom:18px}
				.myupdate-hero-link{display:inline-flex;align-items:center;margin:0;color:inherit;text-decoration:none;border-radius:8px;outline-offset:3px}
				.myupdate-hero-link:focus-visible{outline:2px solid var(--primary-color,#2563eb)}
				.myupdate-hero-logo-link{flex:0 0 62px;height:62px}
				.myupdate-hero-title-link h2{margin:0}
				.myupdate-hero-link:not(.myupdate-hero-link-disabled){cursor:pointer}
				.myupdate-hero-link:not(.myupdate-hero-link-disabled):hover{filter:brightness(1.08);text-decoration:underline}
				.myupdate-hero-link-disabled{cursor:default;color:inherit;text-decoration:none}
				.myupdate-hero{position:static!important;isolation:isolate;overflow:hidden;display:flex;align-items:center;gap:16px;margin:0;padding:14px 18px;border:1px solid var(--border-color-medium,#d7dee7);border-radius:14px;background:radial-gradient(ellipse at 92% 8%,rgba(59,130,246,.15),transparent 38%),linear-gradient(115deg,var(--background-color-high,#fff),var(--background-color,#f1f5fb));box-shadow:0 6px 18px rgba(15,23,42,.06);transition:border-color .18s ease,box-shadow .18s ease,filter .18s ease}
				.myupdate-hero:after{position:absolute;z-index:-1;right:5%;top:-60px;width:210px;height:210px;border:1px solid rgba(59,130,246,.12);border-radius:50%;box-shadow:0 0 0 22px rgba(59,130,246,.035),0 0 0 46px rgba(59,130,246,.025);content:"";pointer-events:none}
				.myupdate-hero-mark{position:relative;display:flex;align-items:center;justify-content:center;flex:0 0 62px;height:62px;border:1px solid rgba(255,255,255,.28);border-radius:16px;background:linear-gradient(145deg,var(--primary-color,#2563eb),#0b4fae);color:#fff;font-size:17px;font-weight:850;letter-spacing:.05em;box-shadow:0 7px 18px rgba(37,99,235,.25),inset 0 1px 0 rgba(255,255,255,.22);text-shadow:0 1px 2px rgba(0,0,0,.16)}
				.myupdate-hero-copy{min-width:0}
				.myupdate-hero-eyebrow{display:block;margin-bottom:4px;color:var(--gray-color-medium,#778397);font-size:10px;font-weight:800;letter-spacing:.14em}
				.myupdate-hero h2{margin:0;color:var(--text-color-high,#1f2937);font-size:1.65rem;font-weight:750;letter-spacing:-.025em}
				.myupdate-hero p{margin:5px 0 0;color:var(--gray-color-medium,#697586);line-height:1.55}
				.myupdate-hero-attribution{display:flex;align-items:baseline;flex-wrap:wrap;gap:5px}
				.myupdate-hero-tagline{font-size:1em}
				.myupdate-hero-author{font-size:.88em;font-weight:500;color:var(--gray-color-medium,#697586);white-space:nowrap}
				.myupdate-status-panel{margin:0 0 10px;padding:12px 16px;border:1px solid var(--border-color-medium,#d5dce5);border-radius:10px;background:var(--background-color-high,#fff);box-shadow:0 5px 18px rgba(15,23,42,.045)}
				.myupdate-status-heading{display:flex;align-items:center;gap:12px;width:100%;min-width:0;margin-bottom:8px}
				.myupdate-status-message{display:flex;align-items:center;width:100%;min-width:0;min-height:42px;box-sizing:border-box;padding:8px 11px;border:1px solid var(--border-color-medium,#e0e6ed);border-left:4px solid #94a3b8;border-radius:8px;background:var(--background-color,#f7f9fc);color:var(--text-color-high,#334155);font-weight:650;line-height:1.5;overflow-wrap:anywhere}
				.myupdate-status-message.state-checked,.myupdate-status-message.state-downloaded,.myupdate-status-message.state-current{background:rgba(22,163,74,.07);color:var(--success-color,#166534);border-left-color:#16a34a}
				.myupdate-status-message.state-downloading,.myupdate-status-message.state-running,.myupdate-status-message.state-verifying{background:rgba(37,99,235,.07);color:var(--info-color,#1d4ed8);border-left-color:#3b82f6}
				.myupdate-status-message.state-error{background:rgba(220,38,38,.07);color:var(--error-color,#b91c1c);border-left-color:#dc2626}
				.myupdate-status-message.state-upgrading{background:rgba(234,88,12,.08);color:var(--warning-color,#c2410c);border-left-color:#f97316}
				.myupdate-status-overview{display:flex;flex-direction:column;align-items:flex-start;gap:6px;margin:0!important;padding:0!important;line-height:1.3}.myupdate-status-note-text{display:block;width:100%;box-sizing:border-box;overflow-wrap:anywhere;margin:0;padding:5px 8px;border:1px solid var(--border-color-low,#e7ebf0);border-radius:7px;background:var(--background-color,#fafbfc);color:var(--gray-color-medium,#687385);font-size:.88em;line-height:1.45}.myupdate-upload-progress{display:block;max-width:100%;overflow-wrap:anywhere;color:var(--text-color-high,#344054);font-size:.88em;line-height:1.4}
				.myupdate-actions{display:block;margin-top:4px;padding-top:4px;border-top:1px solid var(--border-color-low,#e6eaf0)}
				.myupdate-actions-primary{display:flex;align-items:center;flex-wrap:nowrap;gap:8px}
				.myupdate-actions-final{display:flex;justify-content:flex-end}
				.myupdate-actions-primary>.btn{flex:0 0 auto;min-width:104px;min-height:38px;padding:6px 13px;border:0;border-radius:7px;font-weight:700;box-shadow:0 2px 5px rgba(15,23,42,.12)}.myupdate-actions-primary>.cbi-button-action{background:#1673e6!important;color:#fff!important}.myupdate-actions-primary>.cbi-button-positive{background:#16a34a!important;color:#fff!important}.myupdate-actions-primary>.myupdate-upgrade-button{background:#ef5548!important;color:#fff!important}.myupdate-actions-primary>.myupdate-manual-upload-button{background:#7652c8!important;color:#fff!important}.myupdate-actions-primary>.myupdate-stop-button{background:#475569!important;color:#fff!important}
				.myupdate-action-controls{display:flex;align-items:center;flex:0 0 auto;min-width:0;gap:10px;margin-left:8px}.myupdate-action-controls>.myupdate-inline-control{display:flex!important;flex:0 0 auto!important;flex-direction:row!important;align-items:center!important;justify-content:flex-start;gap:5px!important;width:auto!important;min-width:0;max-width:none;margin:0!important;padding:0!important;border:0!important}.myupdate-action-controls>.myupdate-inline-control .cbi-value-title{flex:0 0 auto!important;width:auto!important;margin:0!important;padding:0!important;white-space:nowrap}.myupdate-action-controls>.myupdate-inline-control .cbi-value-field{flex:0 0 auto!important;width:auto!important;min-width:0!important;margin:0!important;padding:0!important}.myupdate-downgrade-row{display:flex!important;flex:0 0 auto!important;flex-direction:row!important;align-items:center!important;gap:6px!important;width:auto!important;min-width:0;margin:0 0 0 2px!important;padding:0!important;border:0!important}.myupdate-downgrade-row .cbi-value-title{display:block!important;flex:0 0 auto!important;float:none!important;width:auto!important;margin:0!important;padding:0!important;white-space:nowrap;line-height:1.2}.myupdate-downgrade-row .cbi-value-field{display:flex!important;flex:0 0 auto!important;float:none!important;width:auto!important;min-width:0!important;margin:0!important;padding:0!important}.myupdate-downgrade-row .myupdate-field-downgrade{display:inline-flex!important;align-items:center!important;width:auto!important;margin:0!important;padding:0!important}.myupdate-downgrade-row .myupdate-field-downgrade input[type=checkbox],.myupdate-downgrade-row .cbi-value-field input[type=checkbox]{display:inline-block!important;width:16px!important;height:16px!important;margin:0!important;vertical-align:middle}.myupdate-downgrade-row .cbi-value-description{display:none!important}
				.myupdate-action-controls>.myupdate-inline-control .cbi-value-title{display:block!important;float:none!important;width:auto!important;margin:0!important;padding:0!important;color:var(--text-color-high,#344054);font-size:.9em;font-weight:700;line-height:1.2;white-space:nowrap;text-align:left}
				.myupdate-action-controls>.myupdate-inline-control .cbi-value-field{display:block!important;float:none!important;width:auto!important;min-width:0;margin:0!important;padding:0!important}
				.myupdate-action-controls>.myupdate-inline-control .cbi-value-description{display:none}.myupdate-action-controls>.myupdate-inline-control .cbi-value-field select,.myupdate-action-controls>.myupdate-inline-control .cbi-value-field input{height:36px;min-height:36px;border:1px solid var(--border-color-medium,#cbd5e1);border-radius:7px;padding:5px 9px;background:var(--background-color-high,#fff);box-shadow:inset 0 1px 2px rgba(15,23,42,.04)}
				.myupdate-action-controls>.myupdate-inline-control:has(.myupdate-field-downgrade){display:flex!important;flex-direction:row;align-items:center;gap:8px;padding:0 2px 3px!important}
				.myupdate-action-controls>.myupdate-inline-control:has(.myupdate-field-downgrade) .cbi-value-title{display:none!important}.myupdate-action-controls>.myupdate-inline-control:has(.myupdate-field-downgrade) .cbi-value-description{display:none}
				.myupdate-field-mode select{width:112px;max-width:112px}
				.myupdate-field-time input{width:100px;max-width:100px}
				.myupdate-field-downgrade input{margin:0}
				.myupdate-progress{margin-top:12px;padding:12px 14px;border:1px solid var(--border-color-low,#e4e9ef);border-radius:8px;background:var(--background-color,#fafbfc)}
				.myupdate-flash-overlay{position:fixed;inset:0;z-index:2147483000;display:flex;align-items:center;justify-content:center;box-sizing:border-box;padding:20px;background:rgba(10,18,32,.78);backdrop-filter:blur(5px);pointer-events:auto;cursor:wait}
				.myupdate-flash-dialog{display:flex;flex-direction:column;align-items:center;width:min(460px,100%);box-sizing:border-box;padding:32px 28px;border:1px solid var(--border-color-medium,#d5dce5);border-radius:16px;background:var(--background-color-high,#fff);box-shadow:0 24px 80px rgba(0,0,0,.32);text-align:center;cursor:default}
				.myupdate-flash-dialog h2{margin:18px 0 8px;color:var(--text-color-high,#1f2937);font-size:1.35rem;font-weight:750}
				.myupdate-flash-message{margin:0;color:var(--text-color-high,#334155);line-height:1.7}
				.myupdate-flash-warning{margin:14px 0 0;padding:10px 12px;border:1px solid rgba(234,88,12,.25);border-radius:8px;background:rgba(234,88,12,.08);color:var(--warning-color,#c2410c);font-size:.9em;line-height:1.55}
				.myupdate-flash-spinner{width:46px;height:46px;border:4px solid var(--border-color-medium,#dbe2ea);border-top-color:var(--primary-color,#2563eb);border-radius:50%;animation:myupdate-flash-spin .85s linear infinite}
				@keyframes myupdate-flash-spin{to{transform:rotate(360deg)}}
				@media(prefers-reduced-motion:reduce){.myupdate-flash-spinner{animation-duration:2.5s}}
				.myupdate-progress-track{height:9px;border-radius:20px;background:var(--border-color-low,#e5eaf0);overflow:hidden}
				.myupdate-progress-fill{height:100%;width:0;background:linear-gradient(90deg,#2563eb,#0d9488);border-radius:20px;transition:width .35s ease}
				.myupdate-progress-label{margin-top:7px;text-align:right;font-size:.85em;color:var(--gray-color-medium,#64748b);font-variant-numeric:tabular-nums}
				.myupdate-page .cbi-section{margin-top:7px;padding:8px 14px 10px;border:1px solid var(--border-color-medium,#d8dee7);border-radius:11px;background:var(--background-color-high,#fff);box-shadow:0 3px 12px rgba(15,23,42,.025)}
				.myupdate-page .cbi-value{padding:7px 0;border-bottom:1px solid var(--border-color-low,#edf0f4)}
				.myupdate-page .cbi-value:has(.myupdate-proxy-uci-field){display:none!important}
				.myupdate-page .cbi-value:last-child{border-bottom:0}
				.myupdate-page .cbi-value-title{padding-top:4px;color:var(--text-color-high,#344054);font-weight:650}
				.myupdate-page .cbi-value-field{min-width:0}
				.myupdate-page input:not([type=checkbox]),.myupdate-page select,.myupdate-page textarea{border-radius:6px}
				.myupdate-page input:focus,.myupdate-page select:focus,.myupdate-page textarea:focus{outline:2px solid rgba(37,99,235,.18);outline-offset:1px}
				.myupdate-page .cbi-value-description{margin-top:4px;color:var(--gray-color-medium,#748094);font-size:.82em;line-height:1.4}
				.myupdate-page .cbi-value:has(.myupdate-settings-heading){display:block;width:100%;margin:0;padding:9px 0 6px;border-bottom:0}
				.myupdate-page .cbi-value:has(.myupdate-settings-heading) .cbi-value-title{display:none}
				.myupdate-page .cbi-value:has(.myupdate-settings-heading) .cbi-value-field{display:block;width:100%;margin:0;padding:0}
				.myupdate-settings-heading{padding:0 0 6px;border-bottom:1px solid var(--border-color-medium,#dce2e9)}
				.myupdate-settings-heading h3{margin:0;color:var(--text-color-high,#253246);font-size:1.02rem;font-weight:750}
				.myupdate-settings-heading p{margin:4px 0 0;color:var(--gray-color-medium,#748094);font-size:.86em;line-height:1.4}
				.myupdate-repo-grid{display:grid;grid-template-columns:515px 110px 471px;gap:14px;width:1124px;min-width:1124px;max-width:none;justify-content:start;align-items:start}
				.myupdate-repo-grid>.cbi-value{display:block;width:auto;min-width:0;margin:0;padding:0 0 8px;border-bottom:1px solid var(--border-color-low,#edf0f4)}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-visibility){display:block!important;border-bottom:0!important;box-shadow:none!important}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-visibility) .cbi-value-title{display:block!important;float:none!important;width:auto!important}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-visibility) .cbi-value-field{display:block!important;float:none!important;width:100%!important}
				.myupdate-repo-grid>.cbi-value .cbi-value-title{display:block;float:none;width:auto;margin:0;padding:0 0 5px;text-align:left;white-space:nowrap}
				.myupdate-repo-grid>.cbi-value .cbi-value-field{display:block;float:none;width:100%;min-width:0;margin:0;padding:0}
				.myupdate-repo-grid>.cbi-value .cbi-value-description{margin-top:4px;font-size:.76em;line-height:1.25;white-space:nowrap}
				.myupdate-repo-grid>.cbi-value .myupdate-repo-input,.myupdate-repo-grid>.cbi-value .myupdate-field-token{display:block;width:100%;max-width:none}
				.myupdate-repo-grid>.cbi-value .myupdate-repo-input input,.myupdate-repo-grid>.cbi-value .myupdate-field-token input{display:block;width:100%;max-width:none;box-sizing:border-box}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token){display:block!important;grid-column:3!important;grid-row:1!important;width:471px!important;min-width:471px!important;max-width:471px!important;flex:0 0 471px!important;box-sizing:border-box}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .cbi-value-title{display:block!important;float:none!important;width:auto!important}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .cbi-value-field,.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token,.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token input{display:block!important;float:none!important;width:100%!important;min-width:0!important;max-width:none!important;box-sizing:border-box!important}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .cbi-value-field{width:471px!important;min-width:471px!important;max-width:471px!important}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token{width:471px!important;min-width:471px!important;max-width:471px!important}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token input{width:471px!important;min-width:471px!important;max-width:471px!important}
								.myupdate-repo-grid>.myupdate-token-hidden{visibility:hidden}
				.myupdate-field-visibility select{width:100%;max-width:100px}
				.myupdate-key-input-row{display:flex;align-items:center;gap:10px;width:min(100%,620px);max-width:680px}
				.myupdate-key-input{flex:0 1 560px;max-width:560px;min-width:0}
				.myupdate-key-input-shell{position:relative;width:100%;max-width:560px}
				.myupdate-token-input-shell{position:relative;display:block;width:100%;min-width:0}
				.myupdate-token-input-shell input{box-sizing:border-box;width:100%;padding-right:42px!important}
				.myupdate-token-input-shell .myupdate-pubkey-reveal{top:50%;right:7px;transform:translateY(-50%)}
				.myupdate-key-input-shell textarea{box-sizing:border-box;width:100%;min-height:3.6em!important;height:3.6em!important;max-width:560px;padding-right:42px!important;white-space:pre-wrap;overflow-wrap:anywhere;word-break:break-all;resize:vertical}
				.myupdate-pubkey-reveal{position:absolute;top:7px;right:7px;z-index:2;display:inline-flex;align-items:center;justify-content:center;width:27px;height:27px;padding:0;border:1px solid var(--border-color-medium,#d8e0e9);border-radius:6px;background:var(--background-color-high,#fff);color:var(--text-color-medium,#64748b);font-size:14px;line-height:1;cursor:pointer}
				.myupdate-pubkey-reveal:hover{color:var(--primary-color,#2563eb);border-color:var(--primary-color,#2563eb)}
				.myupdate-key-convert{display:flex;align-items:center;align-self:center;flex:0 0 auto}

				/* Keep the verification heading tight to the public-key field; no empty spacer row. */
				.myupdate-page .cbi-value:has(.myupdate-settings-heading){margin:0!important;padding:2px 0 3px!important;min-height:0!important}
				.myupdate-page .cbi-value:has(.myupdate-settings-heading) .cbi-value-field{margin:0!important;padding:0!important}
				.myupdate-settings-heading{margin:0!important;padding:0 0 3px!important;min-height:0!important}
				.myupdate-settings-heading .myupdate-heading-top{gap:10px!important}
				/* Align the proxy helper baseline with the verification description. */
				.myupdate-proxy-panel{grid-template-rows:30px auto!important;row-gap:0!important}
				.myupdate-proxy-hint{margin-top:-7px!important}
				.myupdate-page .cbi-value:has(.myupdate-key-input-row){display:block;width:100%;margin:0!important;padding:2px 0 4px!important;min-height:0!important}
				.myupdate-page .cbi-value:has(.myupdate-key-input-row) .cbi-value-title{display:block;float:none;width:auto;padding:0 0 5px;text-align:left}
				.myupdate-page .cbi-value:has(.myupdate-key-input-row) .cbi-value-field{display:block;width:100%;margin:0;padding:0}
				.myupdate-repo-input{display:block;width:100%;max-width:none}
				.myupdate-field-token{display:block;width:100%;max-width:none}
				.myupdate-page .cbi-value:has(.myupdate-path-editor){display:block;width:100%;margin:0;padding:0}
				.myupdate-page .cbi-value:has(.myupdate-path-editor) .cbi-value-title{display:none}
				.myupdate-page .cbi-value:has(.myupdate-path-editor) .cbi-value-field{display:block;width:100%;margin:0;padding:0}
				.myupdate-path-editor{display:grid;grid-template-columns:minmax(0,calc(31% + 80px)) minmax(0,1fr);gap:12px;width:100%;max-width:none;box-sizing:border-box;align-items:start}
				.myupdate-path-left,.myupdate-path-right{min-width:0}
				.myupdate-path-left-heading{margin:0 0 7px;color:var(--text-color-high,#344054);font-weight:700;line-height:1.35}
				.myupdate-path-entry-row{display:flex;align-items:center;gap:8px;width:100%;max-width:none;box-sizing:border-box}
				.myupdate-path-batch-input{flex:1 1 auto;min-width:0;width:100%;height:4.2em!important;min-height:4.2em!important;resize:vertical}
				.myupdate-path-manual-add{flex:0 0 auto;align-self:center;min-width:0;padding:5px 12px}
				.myupdate-browser-toggle{margin-top:8px}
				.myupdate-file-browser{display:block;width:100%;max-width:none;box-sizing:border-box;margin-top:8px;padding:10px;border:1px solid var(--border-color-medium,#d8dee7);border-radius:8px;background:var(--background-color,#fafbfc)}
				.myupdate-browser-toolbar{display:flex;align-items:center;gap:10px;padding-bottom:8px;border-bottom:1px solid var(--border-color-low,#e6eaf0);font-size:.9em}
				.myupdate-browser-path{min-width:0;overflow-wrap:anywhere;font-family:monospace;color:var(--text-color-high,#344054)}
				/* Keep the embedded file browser compact so the page action buttons remain in view. */
				.myupdate-browser-list{max-height:180px;overflow:auto;overscroll-behavior:contain}
				.myupdate-browser-entry{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:7px 3px;border-bottom:1px solid var(--border-color-low,#edf0f4)}
				.myupdate-browser-name{display:inline-flex;align-items:center;gap:8px;min-width:0;overflow-wrap:anywhere;text-align:left}
				.myupdate-browser-directory{border:0;background:transparent;color:var(--link-color,#1769aa);cursor:pointer;padding:4px 0;font-weight:600}
				.myupdate-browser-icon{flex:0 0 auto}
				.myupdate-browser-add{flex:0 0 auto;min-width:0;padding:4px 10px;border-radius:5px}
				.myupdate-browser-restricted,.myupdate-browser-empty,.myupdate-browser-hint{font-size:.88em;color:var(--gray-color-medium,#778397)}
				.myupdate-browser-hint{padding-top:6px}
				.myupdate-path-chips-heading{margin:0 0 8px;color:var(--text-color-high,#344054);font-weight:650}
				.myupdate-path-chips{display:grid;grid-template-columns:repeat(auto-fill,168px);align-content:flex-start;justify-content:start;gap:7px;margin:0;width:100%;box-sizing:border-box}
				.myupdate-path-hint{min-height:1.5em;margin-top:8px;color:var(--gray-color-medium,#778397);font-size:.88em}
				.myupdate-path-chip{position:relative;display:inline-flex;align-items:center;gap:5px;flex:0 0 168px;width:168px;min-width:168px;max-width:168px;box-sizing:border-box;padding:5px 7px;border:1px solid var(--border-color-medium,#dce2e9);border-radius:6px;background:var(--background-color,#f6f8fa);transition:background-color .15s ease,border-color .15s ease,box-shadow .15s ease}
				.myupdate-path-chip:hover,.myupdate-path-chip:focus-within{background:var(--background-color-high,#fff);border-color:var(--primary-color,#2563eb);box-shadow:0 0 0 2px rgba(37,99,235,.10)}
				.myupdate-path-chip-text{flex:1 1 auto;min-width:0;max-width:none;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:.92em}
				.myupdate-path-chip-icon{flex:0 0 auto}
				.myupdate-path-chip-remove{position:relative;z-index:2;display:inline-flex;align-items:center;justify-content:center;flex:0 0 18px;width:18px;height:18px;min-width:18px;min-height:18px;max-height:18px;box-sizing:border-box;margin:0;padding:0;border:0;border-radius:5px;background:transparent;color:var(--gray-color-high,#555);font-size:1.05em;line-height:1;cursor:pointer;pointer-events:auto;touch-action:manipulation;transition:background-color .15s ease,color .15s ease}
				.myupdate-path-chip-remove:hover,.myupdate-path-chip-remove:focus-visible{background:rgba(220,38,38,.12);color:#dc2626;outline:2px solid rgba(220,38,38,.18);outline-offset:1px}
				.myupdate-path-chip-remove:disabled{cursor:wait;opacity:.55}
				@media(max-width:1000px){
					.myupdate-repo-grid{grid-template-columns:minmax(0,1fr) 120px;width:100%;min-width:0;max-width:100%}
					.myupdate-repo-grid>.myupdate-repo-description{grid-column:1;grid-row:2;margin-left:0!important}
					.myupdate-repo-grid>.myupdate-token-description{grid-column:2;grid-row:2;margin-left:0!important}
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token){grid-column:1/-1;width:100%!important;min-width:0!important;max-width:100%!important}
					.myupdate-token-description{white-space:normal}
					.myupdate-repo-grid>.myupdate-token-hidden{display:none}
				}
				@media(max-width:767px){
					.myupdate-page{padding-bottom:20px}
					.myupdate-hero{align-items:flex-start;gap:12px;padding:14px}
					.myupdate-hero-mark{flex-basis:46px;height:46px;border-radius:11px;font-size:14px}
					.myupdate-hero h2{font-size:1.35rem}
					.myupdate-status-panel{padding:12px}
					.myupdate-actions-primary{align-items:flex-end;flex-wrap:wrap}.myupdate-action-controls{flex:1 1 100%;margin:6px 0 0;flex-wrap:wrap}
					.myupdate-actions-primary>.btn{min-width:0}
					.myupdate-action-controls>.myupdate-inline-control:has(.myupdate-field-downgrade){padding-top:0!important}
					.myupdate-repo-grid{grid-template-columns:minmax(0,1fr);width:100%;min-width:0;max-width:100%}
					.myupdate-repo-grid>.myupdate-repo-description,.myupdate-repo-grid>.myupdate-token-description{grid-column:1;grid-row:auto;white-space:normal}
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token){grid-column:auto;width:100%!important;min-width:0!important;max-width:100%!important}
					.myupdate-token-description{white-space:normal}
					.myupdate-path-editor{grid-template-columns:minmax(0,1fr);gap:14px}
					.myupdate-path-chips{grid-template-columns:repeat(auto-fill,168px)}
					.myupdate-key-input-row,.myupdate-path-entry-row{flex-direction:row}
				}
				@media(max-width:420px){
					.myupdate-hero-mark{display:none}
					.myupdate-actions-primary{align-items:stretch;flex-wrap:wrap}.myupdate-action-controls{flex:1 1 100%;flex-wrap:wrap;margin:8px 0 0}
					.myupdate-actions-primary>.btn{flex:1 1 100%}
					.myupdate-path-entry-row{align-items:center}
					.myupdate-path-batch-input{min-width:0}
					.myupdate-key-input-row{flex-direction:column;align-items:stretch}
					.myupdate-key-convert .btn{width:100%}
				}

				/* Visual polish only: preserve the established LuCI layout and control geometry. */
				.myupdate-page .cbi-section{border-color:var(--border-color-medium,#d8dee7);box-shadow:0 5px 18px rgba(15,23,42,.045)}
				.myupdate-settings-heading{border-bottom-color:var(--border-color-medium,#dce2e9)}
				.myupdate-settings-heading h3{letter-spacing:-.012em}
				.myupdate-settings-heading p,.myupdate-page .cbi-value-description{color:var(--gray-color-medium,#748094)}
				.myupdate-hero{border-color:var(--border-color-medium,#d7dee7);box-shadow:0 7px 22px rgba(15,23,42,.045)}
				.myupdate-hero-mark{background:linear-gradient(145deg,var(--primary-color,#2563eb),#0f5fc4);box-shadow:0 6px 16px rgba(37,99,235,.2)}
				.myupdate-status-panel{box-shadow:0 5px 18px rgba(15,23,42,.045)}
				.myupdate-status-message{box-shadow:inset 0 1px 0 rgba(255,255,255,.45)}
				.myupdate-page input:not([type=checkbox]),.myupdate-page select,.myupdate-page textarea{border-color:var(--border-color-medium,#cbd5e1);background-color:var(--background-color-high,#fff);transition:border-color .16s ease,box-shadow .16s ease,background-color .16s ease}
				.myupdate-page input:not([type=checkbox]):hover,.myupdate-page select:hover,.myupdate-page textarea:hover{border-color:var(--gray-color-high,#94a3b8)}
				.myupdate-page input:not([type=checkbox]):focus,.myupdate-page select:focus,.myupdate-page textarea:focus{border-color:var(--primary-color,#2563eb);box-shadow:0 0 0 3px rgba(37,99,235,.11)}
				.myupdate-page input[type=checkbox]{accent-color:var(--primary-color,#2563eb)}
				.myupdate-actions-primary>.btn,.myupdate-browser-toggle,.myupdate-path-manual-add,.myupdate-browser-add,.myupdate-key-convert .btn{transition:filter .15s ease,box-shadow .15s ease,transform .15s ease}
				.myupdate-actions-primary>.btn:hover,.myupdate-browser-toggle:hover,.myupdate-path-manual-add:hover,.myupdate-browser-add:hover,.myupdate-key-convert .btn:hover{filter:brightness(1.045);box-shadow:0 4px 10px rgba(15,23,42,.14)}
				.myupdate-actions-primary>.btn:active,.myupdate-browser-toggle:active,.myupdate-path-manual-add:active,.myupdate-browser-add:active,.myupdate-key-convert .btn:active{transform:translateY(1px)}
				.myupdate-actions-primary>.btn:focus-visible,.myupdate-page button:focus-visible{outline:2px solid var(--primary-color,#2563eb);outline-offset:2px}
				.myupdate-file-browser{box-shadow:inset 0 1px 2px rgba(15,23,42,.025)}
				.myupdate-browser-entry{transition:background-color .14s ease}
				.myupdate-browser-entry:hover{background:rgba(100,116,139,.055)}
				.myupdate-browser-directory:hover{text-decoration:underline}
				.myupdate-path-chip{box-shadow:0 1px 2px rgba(15,23,42,.035)}
				.myupdate-path-chip-remove:hover,.myupdate-path-chip-remove:focus-visible{box-shadow:0 1px 4px rgba(220,38,38,.12)}
				.myupdate-progress{box-shadow:inset 0 1px 2px rgba(15,23,42,.025)}

				/* Modern compact visual system: scoped to MyUpdate, without changing CBI geometry. */
				.myupdate-page{color:var(--text-color-high,#253246)}
				.myupdate-hero{background:linear-gradient(120deg,var(--background-color-high,#fff) 0%,var(--background-color,#f6f8fb) 100%);border-color:var(--border-color-medium,#d8e0e9)}
				.myupdate-hero-eyebrow{color:var(--primary-color,#2563eb);letter-spacing:.16em}
				.myupdate-hero-author{letter-spacing:.01em}
				.myupdate-status-panel{background:var(--background-color-high,#fff);border-color:var(--border-color-medium,#d8e0e9)}
				.myupdate-status-message{border-radius:8px}
				.myupdate-status-note{background:var(--background-color,#f7f9fc);border-color:var(--border-color-low,#e7ebf0)}
				.myupdate-page .cbi-section{background:var(--background-color-high,#fff);border-color:var(--border-color-medium,#d8e0e9);border-radius:10px}
				.myupdate-settings-heading{position:relative;padding:1px 0 8px 10px;border-bottom-color:var(--border-color-low,#e7ebf0)}
				.myupdate-settings-heading:before{position:absolute;top:2px;bottom:10px;left:0;width:3px;border-radius:3px;background:var(--primary-color,#2563eb);content:""}
				.myupdate-settings-heading h3{margin:0 0 5px;font-size:1rem;font-weight:750;letter-spacing:-.015em}
				.myupdate-heading-top{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.08fr);align-items:start;gap:18px;min-width:0}
				.myupdate-heading-copy{min-width:0}
				.myupdate-heading-copy p{max-width:76ch;margin:0;color:var(--gray-color-medium,#748094);font-size:.88em;line-height:1.45}
				.myupdate-proxy-panel{display:grid;grid-template-columns:auto minmax(0,1fr);grid-template-rows:32px auto;align-items:center;column-gap:12px;row-gap:5px;min-width:0;margin:0;padding:0;border:0;border-radius:0;background:transparent}
				.myupdate-proxy-grid-cell{grid-column:2/4;grid-row:2;align-self:start;min-width:0;margin:0!important;padding:0 0 6px!important;border-bottom:1px solid var(--border-color-low,#edf0f4)}
				.myupdate-proxy-grid-cell .myupdate-proxy-panel{width:100%;grid-template-columns:auto minmax(0,1fr);column-gap:12px}
				.myupdate-verify-grid-cell{grid-column:1;grid-row:2;align-self:start;min-width:0;margin:0!important;padding:0 0 6px!important;border-bottom:1px solid var(--border-color-low,#edf0f4)}
				.myupdate-verify-grid-cell .myupdate-heading-top{display:block!important}
				.myupdate-verify-grid-cell .myupdate-settings-heading{border:0!important}
				.myupdate-proxy-grid-cell .myupdate-proxy-input-shell{flex:1 1 260px;max-width:340px}
				.myupdate-proxy-grid-cell .myupdate-proxy-test{flex:0 0 auto;padding-left:10px;padding-right:10px}
				.myupdate-proxy-toggle{grid-column:1;grid-row:1;display:inline-flex;align-items:center;gap:7px;margin:0;font-weight:600;color:var(--text-color-high,#344054);cursor:pointer;white-space:nowrap}
				.myupdate-proxy-toggle input{margin:0}
				.myupdate-proxy-fields{grid-column:2;grid-row:1;min-width:0;margin:0}
				.myupdate-proxy-entry{display:flex;align-items:center;gap:8px;min-width:0}
				.myupdate-proxy-input-shell{position:relative;flex:1 1 auto;min-width:0;width:100%}
				.myupdate-proxy-input{box-sizing:border-box;display:block;min-width:0;width:100%;height:30px;padding-right:42px!important}
				.myupdate-proxy-reveal{position:absolute;top:2px;right:6px;z-index:2}
				.myupdate-proxy-test{flex:0 0 auto;white-space:nowrap}
				.myupdate-proxy-hint{grid-column:1/-1;grid-row:2;min-width:0;margin:0;padding-left:20px;color:var(--gray-color-medium,#748094);font-size:.82em;line-height:1.45;white-space:nowrap}
				.myupdate-proxy-hint[style*="display: none"]{display:none!important}

				.myupdate-settings-heading p{max-width:76ch}
				.myupdate-page .cbi-value-title{font-weight:650}
				.myupdate-page .cbi-value-description{line-height:1.45}
				/* Keep all explanatory/helper copy visually subordinate to field labels. */
				.myupdate-page .cbi-value-description,
				.myupdate-page .myupdate-settings-heading p,
				.myupdate-page .myupdate-heading-copy p,
				.myupdate-page .myupdate-proxy-hint,
				.myupdate-page .myupdate-path-hint{font-size:calc(1em - .5px)}
				/* All helper/prompt copy uses one typeface and one fixed size.
				 * The status banner and its explanatory note are intentionally excluded. */
				.myupdate-page .cbi-value-description,
				.myupdate-page .myupdate-settings-heading p,
				.myupdate-page .myupdate-heading-copy p,
				.myupdate-page .myupdate-proxy-hint,
				.myupdate-page .myupdate-path-hint,
				.myupdate-page .myupdate-hero p{
					font-family:inherit!important;
					font-size:.82em!important;
					font-weight:400!important;
				}
				.myupdate-page input:not([type=checkbox]),.myupdate-page select,.myupdate-page textarea{border-radius:7px;box-shadow:0 1px 2px rgba(15,23,42,.035)}
				.myupdate-page input::placeholder,.myupdate-page textarea::placeholder{color:var(--gray-color-medium,#8993a3);opacity:.85}
				.myupdate-page input:disabled,.myupdate-page select:disabled,.myupdate-page textarea:disabled{background:var(--background-color,#f3f5f8);opacity:.72;cursor:not-allowed}
				.myupdate-actions-primary>.btn{letter-spacing:.005em}
				.myupdate-actions-primary>.cbi-button-action{background:linear-gradient(180deg,#2581ed,#1768cf)!important}
				.myupdate-actions-primary>.cbi-button-positive{background:linear-gradient(180deg,#20ad63,#15934f)!important}
				.myupdate-actions-primary>.myupdate-upgrade-button{background:linear-gradient(180deg,#f36b5f,#df493f)!important}.myupdate-actions-primary>.myupdate-stop-button{background:linear-gradient(180deg,#64748b,#475569)!important}
				.myupdate-browser-toggle,.myupdate-path-manual-add,.myupdate-browser-add,.myupdate-key-convert .btn{border-radius:7px}
				.myupdate-file-browser{background:var(--background-color,#f8fafc);border-color:var(--border-color-medium,#d8e0e9)}
				.myupdate-browser-entry:last-child{border-bottom:0}
				.myupdate-path-chip{background:var(--background-color,#f7f9fc);border-color:var(--border-color-low,#e2e8f0)}
				.myupdate-path-chip-text{color:var(--text-color-high,#344054)}
				.myupdate-path-hint{line-height:1.45}
				.myupdate-progress{background:var(--background-color,#f8fafc);border-color:var(--border-color-low,#e4e9ef)}
				.myupdate-progress-track{background:var(--border-color-low,#e5eaf0)}

				/* Five primary actions share one geometry and interaction model; only their semantic colors differ. */
				.myupdate-actions-primary>.myupdate-action-button{display:inline-flex;flex:1 1 0;align-items:center;justify-content:center;box-sizing:border-box;min-width:104px;min-height:38px;height:38px;margin:0;padding:0 13px;border:0;border-radius:7px;color:#fff!important;font-size:.92em;font-weight:700;line-height:1.2;letter-spacing:.005em;text-align:center;text-decoration:none;white-space:nowrap;box-shadow:0 2px 5px rgba(15,23,42,.12)}
				.myupdate-actions-primary>.myupdate-action-check{background:linear-gradient(180deg,#2581ed,#1768cf)!important}
				.myupdate-actions-primary>.myupdate-action-download{background:linear-gradient(180deg,#20ad63,#15934f)!important}
				.myupdate-actions-primary>.myupdate-action-upload{background:linear-gradient(180deg,#8b68d8,#6842b5)!important}
				.myupdate-actions-primary>.myupdate-action-upgrade{background:linear-gradient(180deg,#f36b5f,#df493f)!important}
				.myupdate-actions-primary>.myupdate-action-stop{background:linear-gradient(180deg,#64748b,#475569)!important}
				.myupdate-progress-fill{background:linear-gradient(90deg,var(--primary-color,#2563eb),#0d9488)}
				.myupdate-page button:focus-visible,.myupdate-page input:focus-visible,.myupdate-page select:focus-visible,.myupdate-page textarea:focus-visible{outline:2px solid var(--primary-color,#2563eb);outline-offset:2px}
				@media(max-width:767px){
					.myupdate-settings-heading{padding-left:9px}
					.myupdate-verify-grid-cell{grid-column:1/-1!important;grid-row:auto!important}
					.myupdate-proxy-grid-cell{grid-column:1/-1!important;grid-row:auto!important}
					.myupdate-proxy-grid-cell .myupdate-proxy-panel{grid-template-columns:auto minmax(0,1fr);column-gap:10px}
					.myupdate-heading-top{display:block}
					.myupdate-heading-copy{margin-bottom:8px}
					.myupdate-proxy-panel{grid-template-columns:auto minmax(0,1fr);grid-template-rows:auto auto;column-gap:10px;row-gap:6px}
					.myupdate-proxy-fields{grid-column:2;grid-row:1}
					.myupdate-proxy-entry{min-width:0}
					.myupdate-proxy-hint{grid-column:1/-1;grid-row:2;padding-left:20px;white-space:normal}
					.myupdate-proxy-test{min-height:34px}
					.myupdate-proxy-test{min-height:34px}
					.myupdate-status-note{align-items:flex-start}
				}

				@media(prefers-reduced-motion:reduce){.myupdate-page *{transition:none!important;scroll-behavior:auto!important}}
				/* Keep explanatory copy on one line; use the available row width instead of shrinking or wrapping text. */
				.myupdate-status-note-text,
				.myupdate-heading-copy p,
				.myupdate-page .cbi-value-description,
				.myupdate-proxy-hint {
					font-family:inherit!important;
					font-size:.92rem!important;
					font-weight:400!important;
					line-height:1.6!important;
					color:var(--gray-color-medium,#697586)!important;
					letter-spacing:normal!important;
					white-space:nowrap!important;
					max-width:none!important;
					display:block;
					opacity:1;
					overflow:visible!important;
				}
				/* Give heading descriptions and the proxy hint the full available row. */
				.myupdate-heading-top:not(:has(.myupdate-proxy-panel)){grid-template-columns:minmax(0,1fr)}
				.myupdate-heading-top:has(.myupdate-proxy-panel){grid-template-columns:minmax(0,1fr)}
				.myupdate-heading-copy,.myupdate-heading-copy p{width:100%;max-width:none!important}
				.myupdate-proxy-panel{grid-column:1/-1;width:100%;grid-template-columns:auto minmax(0,1fr)}
				.myupdate-proxy-hint{width:100%;min-width:0;padding-left:20px;white-space:nowrap!important}
				.myupdate-page .cbi-value-description{width:max-content;max-width:none!important}
				.myupdate-key-input-shell textarea{-webkit-text-security:disc}
				/* Keep the proxy controls on the same horizontal row as the verification heading. */
				.myupdate-repo-grid>.myupdate-proxy-grid-cell{
					grid-column:2/4!important;
					grid-row:2!important;
					align-self:start!important;
					min-width:0!important;
				}
				.myupdate-repo-grid>.myupdate-verify-grid-cell{
					grid-column:1!important;
					grid-row:2!important;
				}
				.myupdate-proxy-panel{
					display:grid!important;
					grid-template-columns:max-content minmax(0,1fr)!important;
					grid-template-rows:25px auto!important;
					align-items:center!important;
					column-gap:10px!important;
					row-gap:0!important;
					width:100%!important;
				}
				.myupdate-proxy-toggle{grid-column:1!important;grid-row:1!important;white-space:nowrap!important}
				.myupdate-proxy-fields{grid-column:2!important;grid-row:1!important;min-width:0!important;width:100%!important}
				.myupdate-proxy-entry{display:flex!important;align-items:center!important;gap:7px!important;min-width:0!important;width:100%!important}
				.myupdate-proxy-input-shell{flex:0 1 250px!important;width:250px!important;max-width:250px!important;min-width:120px!important}
				.myupdate-proxy-input{width:100%!important;min-width:0!important;box-sizing:border-box!important}
				.myupdate-proxy-test{flex:0 0 auto!important;white-space:nowrap!important}
				.myupdate-proxy-hint{
					grid-column:1/-1!important;
					grid-row:2!important;
					margin:0!important;
					padding:0 0 0 0!important;
					line-height:1.45!important;
					white-space:nowrap!important;
				}
				@media(max-width:767px){
					.myupdate-repo-grid>.myupdate-proxy-grid-cell{grid-column:1/-1!important;grid-row:auto!important}
					.myupdate-proxy-panel{grid-template-columns:max-content minmax(0,1fr)!important;grid-template-rows:auto auto!important}
					.myupdate-proxy-input-shell{flex:1 1 160px!important;width:auto!important;max-width:100%!important}
					.myupdate-proxy-hint{grid-column:1/-1!important;grid-row:2!important;white-space:normal!important}
				}
				

				/* Final layout correction: restore breathing room beside the LuCI blue heading rail. */
				.myupdate-settings-heading{
					box-sizing:border-box!important;
					padding-left:14px!important;
				}
				.myupdate-settings-heading:before{left:0!important}
				.myupdate-verify-grid-cell .myupdate-settings-heading{
					padding-left:14px!important;
				}
				/* Remove the legacy fixed 471px Token sizing; let the grid allocate real width. */
				.myupdate-repo-grid{
					grid-template-columns:minmax(0,1fr) 110px minmax(320px,1fr)!important;
					width:100%!important;min-width:0!important;max-width:100%!important;
					box-sizing:border-box!important;
				}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token){
					grid-column:3!important;grid-row:1!important;
					width:100%!important;min-width:0!important;max-width:none!important;
					flex:initial!important;box-sizing:border-box!important;
				}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .cbi-value-field,
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token,
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-token-input-shell,
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token input{
					width:100%!important;min-width:0!important;max-width:100%!important;
					box-sizing:border-box!important;
				}
				.myupdate-token-input-shell{position:relative!important;width:100%!important;min-width:0!important}
				.myupdate-token-input-shell .myupdate-pubkey-reveal{
					position:absolute!important;top:50%!important;right:7px!important;
					transform:translateY(-50%)!important;
				}
				.myupdate-token-input-shell>button:not(.myupdate-pubkey-reveal){display:none!important}
				/* Keep the proxy label, full-width address field and test button on one line. */
				.myupdate-repo-grid>.myupdate-proxy-grid-cell{
					grid-column:2/4!important;grid-row:2!important;
					align-self:start!important;min-width:0!important;
					padding-left:0!important;
				}
				.myupdate-repo-grid>.myupdate-verify-grid-cell{
					grid-column:1!important;grid-row:2!important;min-width:0!important;
				}
				.myupdate-proxy-panel{
					display:grid!important;
					grid-template-columns:max-content minmax(0,1fr)!important;
					grid-template-rows:30px auto!important;
					align-items:center!important;
					column-gap:12px!important;row-gap:0!important;
					width:100%!important;min-width:0!important;
				}
				.myupdate-proxy-toggle{
					grid-column:1!important;grid-row:1!important;
					display:inline-flex!important;align-items:center!important;
					align-self:center!important;white-space:nowrap!important;
				}
				.myupdate-proxy-fields{
					grid-column:2!important;grid-row:1!important;
					width:100%!important;min-width:0!important;
				}
				.myupdate-proxy-entry{
					display:flex!important;align-items:center!important;
					gap:9px!important;width:100%!important;min-width:0!important;
				}
				.myupdate-proxy-input-shell{
					position:relative!important;flex:1 1 0!important;
					width:auto!important;max-width:none!important;min-width:220px!important;
				}
				.myupdate-proxy-input{
					width:100%!important;min-width:0!important;box-sizing:border-box!important;
					padding-right:42px!important;
				}
				.myupdate-proxy-test{flex:0 0 auto!important;white-space:nowrap!important}
				.myupdate-proxy-hint{
					grid-column:1/-1!important;grid-row:2!important;
					margin:0!important;padding:0!important;
					line-height:1.45!important;white-space:nowrap!important;
				}
				/* One identical star control for Minisign, Token and proxy; only field masking differs. */
				.myupdate-pubkey-reveal,.myupdate-proxy-reveal{
					width:27px!important;height:27px!important;
					font-family:inherit!important;font-size:14px!important;
					line-height:1!important;text-align:center!important;
				}
				@media(max-width:1000px){
					.myupdate-repo-grid{grid-template-columns:minmax(0,1fr) 110px!important}
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token){
						grid-column:1/-1!important;grid-row:auto!important;
						width:100%!important;min-width:0!important;
					}
					.myupdate-repo-grid>.myupdate-proxy-grid-cell{grid-column:1/-1!important;grid-row:auto!important}
				}
				@media(max-width:767px){
					.myupdate-repo-grid{grid-template-columns:minmax(0,1fr)!important}
					.myupdate-repo-grid>.myupdate-proxy-grid-cell,
					.myupdate-repo-grid>.myupdate-verify-grid-cell{grid-column:1/-1!important;grid-row:auto!important}
					.myupdate-proxy-panel{grid-template-columns:max-content minmax(0,1fr)!important;grid-template-rows:auto auto!important}
					.myupdate-proxy-input-shell{flex:1 1 0!important;min-width:0!important}
					.myupdate-proxy-hint{white-space:normal!important}
				}

				/* Preserve the original full-width Token column; only proxy controls flex. */
				.myupdate-repo-grid{
					grid-template-columns:515px 110px 471px!important;
					width:1124px!important;min-width:1124px!important;max-width:none!important;
					justify-content:start!important;box-sizing:border-box!important;
				}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token){
					grid-column:3!important;grid-row:1!important;
					width:471px!important;min-width:471px!important;max-width:471px!important;
				}
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .cbi-value-field,
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token,
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-token-input-shell,
				.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token input{
					width:471px!important;min-width:471px!important;max-width:471px!important;
					box-sizing:border-box!important;
				}
				.myupdate-token-input-shell{position:relative!important;display:block!important;width:471px!important;min-width:471px!important;max-width:471px!important}
				.myupdate-token-input-shell input{width:471px!important;min-width:471px!important;max-width:471px!important;box-sizing:border-box!important;padding-right:42px!important}
				.myupdate-token-input-shell>button{display:none!important}
				.myupdate-token-input-shell>.myupdate-pubkey-reveal{display:inline-flex!important;position:absolute!important;top:50%!important;right:7px!important;transform:translateY(-50%)!important}
				/* The proxy hint has no separator line; match the verification title/description rhythm. */
				.myupdate-repo-grid>.myupdate-proxy-grid-cell{
					border:0!important;box-shadow:none!important;
					padding:0!important;margin:0!important;
				}
				.myupdate-repo-grid>.myupdate-verify-grid-cell{
					border:0!important;box-shadow:none!important;
					padding:0!important;margin:0!important;
				}
				.myupdate-proxy-panel{
					display:grid!important;
					grid-template-columns:max-content minmax(0,1fr)!important;
					grid-template-rows:auto auto!important;
					align-items:start!important;align-content:start!important;
					column-gap:12px!important;row-gap:0!important;
					width:100%!important;min-width:0!important;
				}
				.myupdate-proxy-toggle{
					grid-column:1!important;grid-row:1!important;
					align-self:start!important;margin:0!important;
					min-height:1.2em!important;line-height:1.2!important;
				}
				.myupdate-proxy-fields{grid-column:2!important;grid-row:1!important;min-width:0!important;width:100%!important}
				.myupdate-proxy-entry{display:flex!important;align-items:center!important;gap:9px!important;width:100%!important;min-width:0!important}
				.myupdate-proxy-input-shell{position:relative!important;flex:1 1 0!important;width:auto!important;max-width:none!important;min-width:220px!important}
				.myupdate-proxy-test{flex:0 0 auto!important;white-space:nowrap!important}
				.myupdate-proxy-hint{
					grid-column:1/-1!important;grid-row:2!important;
					margin:5px 0 0!important;padding:0!important;
					line-height:1.45!important;white-space:nowrap!important;
				}
				.myupdate-verify-grid-cell .myupdate-settings-heading{padding-top:0!important}
				.myupdate-verify-grid-cell .myupdate-settings-heading h3{margin:0 0 5px!important;line-height:1.2!important}
				.myupdate-verify-grid-cell .myupdate-settings-heading p{margin:0!important;line-height:1.45!important}
				@media(max-width:1000px){
					.myupdate-repo-grid{grid-template-columns:minmax(0,1fr) 110px!important;width:100%!important;min-width:0!important;max-width:100%!important}
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token){grid-column:1/-1!important;grid-row:auto!important;width:100%!important;min-width:0!important;max-width:100%!important}
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .cbi-value-field,
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token,
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-token-input-shell,
					.myupdate-repo-grid>.cbi-value:has(.myupdate-field-token) .myupdate-field-token input{width:100%!important;min-width:0!important;max-width:100%!important}
					.myupdate-token-input-shell,.myupdate-token-input-shell input{width:100%!important;min-width:0!important;max-width:100%!important}
				}
				@media(max-width:767px){
					.myupdate-repo-grid{grid-template-columns:minmax(0,1fr)!important}
					.myupdate-repo-grid>.myupdate-proxy-grid-cell,.myupdate-repo-grid>.myupdate-verify-grid-cell{grid-column:1/-1!important;grid-row:auto!important}
					.myupdate-proxy-panel{grid-template-columns:max-content minmax(0,1fr)!important;grid-template-rows:auto auto!important}
					.myupdate-proxy-input-shell{min-width:0!important}
					.myupdate-proxy-hint{white-space:normal!important}
				}


				/* Final prompt typography: one shared size for every helper copy.
				 * Keep the update-status banner and its note intentionally unchanged. */
				.myupdate-page .cbi-value-description,
				.myupdate-page .myupdate-settings-heading p,
				.myupdate-page .myupdate-heading-copy p,
				.myupdate-page .myupdate-proxy-hint,
				.myupdate-page .myupdate-path-hint,
				.myupdate-page .myupdate-hero p {
					font-family:inherit!important;
					font-size:.82em!important;
					font-weight:400!important;
					line-height:1.45!important;
				}
				/* Center the proxy label against the address input and test button. */
				.myupdate-proxy-panel{grid-template-rows:30px auto!important;align-items:center!important}
				.myupdate-proxy-toggle{
					display:inline-flex!important;
					align-items:center!important;
					align-self:center!important;
					min-height:30px!important;
					margin:0!important;
					line-height:1.45!important;
				}
				.myupdate-proxy-toggle input{align-self:center!important;margin:0 6px 0 0!important}
				/* Keep both descriptions on one baseline without wrapping the proxy hint. */
				.myupdate-verify-grid-cell .myupdate-settings-heading p{
					margin:0!important;
					line-height:1.45!important;
					white-space:nowrap!important;
				}
				.myupdate-proxy-hint{
					margin:0!important;
					padding:0!important;
					line-height:1.45!important;
					white-space:nowrap!important;
				}
				@media(max-width:767px){
					.myupdate-verify-grid-cell .myupdate-settings-heading p,
					.myupdate-proxy-hint{white-space:normal!important}
				}

			`);

			return E('div', { 'class': 'cbi-map myupdate-page' }, [
				style,
				(function() {
					var repoUrl = String(cfg.repo_url || '').trim();
					var validRepoUrl = /^https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+(?:\.git)?\/?$/i.test(repoUrl);
					var makeHeroLink = function(content, className) {
						if (!validRepoUrl)
							return E('span', { 'class': className + ' myupdate-hero-link-disabled' }, [ content ]);
						return E('a', { 'class': className, href: repoUrl.replace(/\/$/, ''), target: '_blank', rel: 'noopener noreferrer', title: _('打开配置的 GitHub 仓库') }, [ content ]);
					};
					var hero = E('div', { 'class': 'myupdate-hero' }, [
						makeHeroLink(E('div', { 'class': 'myupdate-hero-mark', 'aria-hidden': 'true' }, [ 'OTA' ]), 'myupdate-hero-link myupdate-hero-logo-link'),
						E('div', { 'class': 'myupdate-hero-copy' }, [
							E('span', { 'class': 'myupdate-hero-eyebrow' }, _('SYSTEM MAINTENANCE')),
							makeHeroLink(E('h2', {}, [ _('固件在线升级') ]), 'myupdate-hero-link myupdate-hero-title-link'),
							E('p', { 'class': 'myupdate-hero-attribution' }, [
								makeHeroLink(E('span', { 'class': 'myupdate-hero-attribution-link-content' }, [
									E('span', { 'class': 'myupdate-hero-tagline' }, _('一个用于管理自定义固件升级的插件')),
									E('span', { 'class': 'myupdate-hero-author' }, '—— RodmanWang')
								]), 'myupdate-hero-link myupdate-hero-attribution-link')
							])
						])
					]);
					return hero;
				})(),
				mapNode,
				flashOverlay
			]);
		});
	}
});
