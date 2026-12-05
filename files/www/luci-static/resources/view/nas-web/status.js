'use strict';
'require fs';
'require rpc';
'require ui';
'require view';

/*
 * reject:true 很关键：rpc.js 的 handleCallReply 只在 req.raise（即声明里的
 * reject）为真时才对非零 ubus 码抛错，否则失败会 resolve 出一个真值。
 * 官方 system/startup.js 用 `if (ret) throw` 判失败，正是踩在这个默认行为上。
 */
var callRcInit = rpc.declare({
	object: 'rc',
	method: 'init',
	params: ['name', 'action'],
	reject: true
});

function kv(k, v) {
	return E('tr', { 'class': 'tr' }, [
		E('td', { 'class': 'td left', 'style': 'width:35%' }, k),
		E('td', { 'class': 'td left' }, v)
	]);
}

function bytes(kb) {
	var n = parseInt(kb, 10);
	if (isNaN(n)) return '—';
	if (n < 1024) return n + ' KB';
	if (n < 1048576) return (n / 1024).toFixed(1) + ' MB';
	return (n / 1048576).toFixed(2) + ' GB';
}

return view.extend({
	load: function() {
		return fs.exec_direct('/usr/bin/nasctl', ['json']).then(function(res) {
			var st = {};
			try { st = JSON.parse(res); } catch (e) {}
			return st;
		}).catch(function(e) {
			return { error: String(e) };
		});
	},

	handleAction: function(action, ev) {
		if (ev) ev.target.blur();
		return callRcInit('nas-web', action).then(function() {
			ui.addNotification(null, E('p', _('已发送 %s，稍等几秒后点「刷新」查看').format(action)), 'info');
		}).catch(function(e) {
			ui.addNotification(null, E('p', _('执行失败：%s').format(e.message || e)), 'error');
		});
	},

	handleClearLog: function(ev) {
		if (ev) ev.target.blur();
		return fs.exec_direct('/usr/bin/nasctl', ['log-clear']).then(function() {
			location.reload();
		}).catch(function(e) {
			ui.addNotification(null, E('p', _('清理失败：%s').format(e.message || e)), 'error');
		});
	},

	render: function(st) {
		var title = E('h2', { 'name': 'content' }, _('轻 NAS - 状态'));

		if (st.error || st.url == null) {
			return E('div', { 'class': 'cbi-map' }, [
				title,
				E('div', { 'class': 'cbi-section' },
					E('p', { 'class': 'warning' },
						_('读取状态失败，请先在 SSH 里执行 nasctl setup 完成初始化。')))
			]);
		}

		var rows = [
			kv(_('服务状态'), st.running === true
				? E('span', { 'style': 'color:green;font-weight:bold' }, _('运行中（%s）').format(st.listening === true ? _('端口已监听') : _('端口未监听')))
				: E('span', { 'style': 'color:red;font-weight:bold' }, _('未运行'))),
			kv(_('访问地址'), E('a', { href: st.url, target: '_blank', rel: 'noreferrer' }, st.url)),
			kv(_('开机自启'), st.autostart === true ? _('已开启') : _('未开启')),
			kv(_('存储目录'), st.root),
			kv(_('缓存目录'), st.cache_dir || _('（未启用）')),
			kv(_('硬盘容量'), st.disk_total ? _('%s 总 / %s 已用 / %s 可用').format(st.disk_total, st.disk_used, st.disk_free) : '—'),
			kv(_('缩略图缓存'), bytes(st.cache_kb)),
			kv(_('数据库大小'), bytes(st.db_kb)),
			kv(_('系统内存'), st.mem_total ? _('%s MB 总 / %s MB 可用').format(st.mem_total, st.mem_avail) : '—'),
			kv(_('系统负载'), st.load || '—'),
			kv(_('登录有效期'), st.token_ttl || '—'),
			kv(_('缩略图线程 / 优先级'), _('%s / %s').format(st.threads, st.nice)),
			kv(_('引擎版本'), st.engine)
		];

		var buttons = E('div', { 'class': 'right', 'style': 'margin-top:.5em' }, [
			E('button', { 'class': 'btn cbi-button cbi-button-positive',
				click: ui.createHandlerFn(this, 'handleAction', 'restart') }, _('重启服务')),
			E('button', { 'class': 'btn cbi-button cbi-button-action',
				click: ui.createHandlerFn(this, 'handleAction', 'start') }, _('启动')),
			E('button', { 'class': 'btn cbi-button cbi-button-negative',
				click: ui.createHandlerFn(this, 'handleAction', 'stop') }, _('停止')),
			E('button', { 'class': 'btn cbi-button',
				click: function() { location.reload(); } }, _('刷新'))
		]);

		var loglines = Array.isArray(st.log) ? st.log : [];

		return E('div', { 'class': 'cbi-map' }, [
			title,
			E('div', { 'class': 'cbi-section' }, [
				E('div', { 'class': 'cbi-section-descr' },
					_('下面是轻 NAS（filebrowser）的运行状态。改参数请去「设置」页保存并应用。')),
				E('table', { 'class': 'table' }, rows),
				buttons
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('div', { 'style': 'display:flex;justify-content:space-between;align-items:center' }, [
					E('h3', { 'style': 'margin:0' }, _('最近日志')),
					E('button', { 'class': 'btn cbi-button cbi-button-neutral',
						click: ui.createHandlerFn(this, 'handleClearLog') }, _('清理日志'))
				]),
				E('div', { 'style': 'max-height:22em;overflow:auto;margin-top:.5em' },
					loglines.length
						? E('pre', { 'style': 'white-space:pre-wrap;word-break:break-all;margin:0' }, loglines.join('\n'))
						: E('em', {}, _('暂无日志'))),
				E('div', { 'class': 'small' },
					_('「清理日志」只在系统日志里插一条分隔标记，标记以上的旧记录不再显示；日志存在内存环形缓冲里，不会动其它服务的记录，路由器重启后自动清空。'))
			])
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
