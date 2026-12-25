// Loaded by yuzu-server.py before the upstream AppScreen script.
window.seedSendCopy = async function () {
    const params = new URLSearchParams(location.search);
    const device = params.get('device') || 'phone';
    const locale = params.get('lang') || 'en-US';
    if (!['phone', 'tablet', 'mac'].includes(device) || !['en-US', 'tr-TR'].includes(locale)) return;
    if (device === 'mac' && locale !== 'en-US') return;
    const copy = await (await fetch('/app-store-screenshots/copy.json')).json();
    const names = ['01_History', '02_Devices', '03_Transfers', '04_Pairing', '05_Settings'];
    const dims = device === 'phone' ? [1320,2868] : device === 'tablet' ? [2064,2752] : [2880,1800];
    const folder = device === 'phone' ? 'APP_IPHONE_67' : device === 'tablet' ? 'APP_IPAD_PRO_3GEN_129' : 'APP_DESKTOP';
    state.screenshots = [];
    state.selectedIndex = 0;
    state.outputDevice = 'custom';
    state.customWidth = dims[0]; state.customHeight = dims[1];
    state.currentLanguage = 'en'; state.projectLanguages = ['en'];
    const indices = device === 'mac' ? [0,1,2,4] : [0,1,2,3,4];
    for (let position = 0; position < indices.length; position++) {
        const index = indices[position];
        const name = device === 'mac' && position === 3 ? '04_Settings' : names[index];
        const path = device === 'mac' ? '/screenshots/apple/macos/en-US/' + name + '.png'
            : '/screenshots/apple/' + locale + '/' + (device === 'phone' ? 'iPhone 17 Pro Max-' : 'iPad Pro 13-inch (M5)-') + name + '.png';
        const blob = await (await fetch(path)).blob();
        const src = await new Promise(resolve => { const reader = new FileReader(); reader.onload = () => resolve(reader.result); reader.readAsDataURL(blob); });
        const img = new Image();
        await new Promise((resolve,reject) => { img.onload=resolve; img.onerror=reject; img.src=src; });
        createNewScreenshot(img,src,name,'en',device === 'phone' ? 'iPhone' : 'iPad');
        const slide = state.screenshots[position];
        slide.background.gradient.stops = [{color:['#dbeaff','#d9f5ee','#e8dfff','#ffead8','#dbeaff'][index],position:0},{color:['#8eb9ff','#91d9c8','#b7a0f5','#ffbd8c','#a7ccff'][index],position:100}];
        slide.text.headlines = {en:copy[locale][index][0]};
        slide.text.headlineSize = Math.round(Math.min(...dims)*0.055);
        slide.text.headlineWeight = '700';
        slide.text.headlineColor = '#142b50';
        slide.text.subheadlineEnabled = true;
        slide.text.subheadlines = {en:copy[locale][index][1]};
        slide.text.subheadlineSize = Math.round(Math.min(...dims)*0.025);
        slide.text.subheadlineColor = '#304a70';
        slide.text.subheadlineOpacity = 100;
        slide.text.offsetY = 5;
        slide.screenshot.scale = device === 'mac' ? 76 : 78;
        slide.screenshot.y = 62;
        slide.screenshot.cornerRadius = device === 'mac' ? 0 : 8;
        // Mac window captures already have transparent rounded corners.
        // YUZU's rectangular shadow fill otherwise shows through as black.
        if (device === 'mac') slide.screenshot.shadow.enabled = false;
    }
    syncUIWithState(); updateScreenshotList(); updateCanvas();
    const banner = document.createElement('div');
    banner.style = 'position:fixed;bottom:8px;right:8px;background:#162d50;color:white;padding:12px;z-index:99999';
    document.body.append(banner);
    banner.textContent = 'SendCopy imported: ' + device + ' ' + locale;
    if (params.get('export') === '1') {
        for (let i=0;i<state.screenshots.length;i++) {
            const canvas=document.createElement('canvas'), ctx=canvas.getContext('2d');
            renderScreenshotToCanvas(i,canvas,ctx,{width:dims[0],height:dims[1]},1);
            const blob=await new Promise(resolve=>canvas.toBlob(resolve,'image/png'));
            const name=device === 'mac' && i === 3 ? '04_Settings' : names[indices[i]];
            const response=await fetch('/yuzu-output/'+(device==='mac'?'macos':'ios')+'/'+locale+'/'+folder+'/'+name+'.png',{method:'POST',body:blob});
            if (!response.ok) throw Error('Export failed: '+name);
        }
        banner.textContent='Export complete: '+device+' '+locale;
        if (window.parent !== window) window.parent.postMessage({type:'yuzu-done',device,locale}, location.origin);
    }
};
