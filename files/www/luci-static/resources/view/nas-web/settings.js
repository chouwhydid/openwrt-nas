'use strict';
'require form';
'require view';

/*
 * validation.js 的判定是 `if (valid !== true) 判非法`，返回 null 也算失败——
 * 通过时必须写 return true，返回的字符串会直接当成输入框的报错文案。
 * 另外 vfunc 只在「值非空」时被调用：空值由 rmempty/optional 在前面拦掉，
 * 所以这里不用重复判空。
 */
function pathValue(section_id, value) {
	if (value.charAt(0) !== '/')
		return _('必须是绝对路径（以 / 开头）');
	if (/[\s"']/.test(value))
		/* procd 把 command 参数原样交给内核，路径里的空格会被拆成两个参数，服务直接起不来 */
		return _('不能包含空格或引号（procd 传参限制）');
	return true;
}

return view.extend({
	render: function() {
		var m, s, o;

		m = new form.Map('nas-web', _('轻 NAS - 设置'),
			_('<p>这里修改的是网页文件服务（filebrowser）的运行参数，保存并应用后立即生效。</p>' +
				'<p>所有路径不能包含空格。账号与登录密码请在 SSH 里用 <code>nasctl passwd</code> 管理。</p>'));

		s = m.section(form.NamedSection, 'main', 'nas', _('服务参数'));
		s.anonymous = true;
		s.addremove = false;

		o = s.option(form.Value, 'root', _('存储目录'),
			_('移动硬盘的挂载点，例如 <code>/mnt/sda1</code>。目录不存在时服务无法启动。'));
		o.rmempty = false;
		o.placeholder = '/mnt/sda1';
		o.validate = pathValue;

		o = s.option(form.Value, 'port', _('监听端口'),
			_('浏览器访问 http://路由器IP:端口 。不能与 LuCI 的 80/443 冲突。'));
		o.rmempty = false;
		o.datatype = 'port';
		o.default = '8080';

		o = s.option(form.Value, 'addr', _('监听地址'),
			_('<code>0.0.0.0</code> 表示局域网都能访问；只想本机访问填 <code>127.0.0.1</code>。'));
		o.default = '0.0.0.0';
		o.datatype = 'or(ip4addr,ip6addr,host)';

		o = s.option(form.Value, 'cache_dir', _('缩略图缓存目录'),
			_('建议放在硬盘上（如 <code>/mnt/sda1/.nas-web-cache</code>）避免占满路由器 flash；留空则不缓存。'));
		o.placeholder = '/mnt/sda1/.nas-web-cache';
		o.validate = pathValue;

		o = s.option(form.Value, 'threads', _('缩略图线程数'),
			_('双核路由器建议 1-2，调高会拖慢整个路由器。'));
		o.datatype = 'and(uinteger,range(0,8))';
		o.default = '2';

		o = s.option(form.Value, 'nice', _('进程优先级'),
			_('nice 值，越大越让路给路由器主业务。0 到 19，默认 10。'));
		o.datatype = 'and(integer,range(0,19))';
		o.default = '10';

		o = s.option(form.Value, 'extra_flags', _('附加参数'),
			_('追加任意 filebrowser 启动参数，例如 <code>--disableThumbnails</code>、<code>--baseURL /nas</code>。留空表示无。'));
		o.placeholder = '';

		o = s.option(form.Value, 'token_ttl', _('登录有效期'),
			_('登录一次后浏览器能免密进入的时间，格式如 <code>30m</code>、<code>1h</code>、<code>12h</code>。' +
				'注意：登录凭证存在浏览器的 localStorage 里，关掉浏览器不会清除，只有到期或手动「退出登录」才需要重新输密码。'));
		o.rmempty = false;
		o.default = '1h';
		/*
		 * 必须是「数字+单位」：filebrowser 解析不了的值不会报错，进程照常起来，
		 * 只是悄悄退回内置默认的 2h —— 想收紧到 30m 的人会被静默放宽。
		 */
		o.validate = function(section_id, value) {
			if (!/^[0-9]+[smhd]$/i.test(value))
				return _('格式不对：只能是数字紧跟单位 s/m/h/d，例如 30m、1h、12h');
			return true;
		};

		return m.render();
	}
});
