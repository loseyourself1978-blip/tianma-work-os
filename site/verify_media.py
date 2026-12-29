"""Release media integrity check. No network, model calls or file mutation."""
import argparse
import hashlib
from html.parser import HTMLParser
import json
import re
from pathlib import Path
import struct


class Images(HTMLParser):
    def __init__(self):
        super().__init__()
        self.images = []
        self.videos = []
        self.sources = []
        self.links = []
        self.text = []
        self.current_link = None
    def handle_starttag(self, tag, attrs):
        if tag == 'video':
            self.videos.append(dict(attrs))
        if tag == 'source':
            self.sources.append(dict(attrs))
        if tag == 'img':
            self.images.append(dict(attrs))
        if tag == 'a':
            self.current_link = dict(attrs)
            self.current_link['text'] = ''
            self.links.append(self.current_link)
    def handle_data(self, data):
        self.text.append(data)
        if self.current_link is not None:
            self.current_link['text'] += data
    def handle_endtag(self, tag):
        if tag == 'a':
            self.current_link = None


def check_download(document, html, version, build, url):
    downloads = [a for a in document.links if a['href'].endswith('.dmg')]
    assert len(downloads) == 1 and downloads[0]['href'] == url
    assert downloads[0]['text'].strip() == 'Download for Mac 下载'
    assert downloads[0]['aria-describedby'] == 'download-title download-platform'
    title = f'<h2 id="download-title">TWOS {version} <span>Build {build}</span></h2>'
    assert html.count(title) == 1
    text = ' '.join(document.text)
    assert not re.search(r'\bRC\s*\d+|candidate|候选|业务验收尚未通过|approval is pending', text, re.I)
    assert set(re.findall(r'\bTWOS (\d+\.\d+\.\d+)\b', text)) == {version}
    assert set(re.findall(r'\bBuild (\d+\.\d+)\b', text)) == {build}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--interface-version', required=True)
    parser.add_argument('--interface-build', required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent
    m = json.loads((root / 'assets/product/media-manifest.json').read_text())
    interface = m['interface']
    assert interface['version'] == args.interface_version, 'Stale interface version'
    assert interface['build'] == args.interface_build, 'Stale interface build'
    assert interface['kind'] == 'REAL_MACOS_WINDOW_CAPTURE'
    assert interface['privacy_review']
    outfits = m['nyra']['outfits']
    assert {x['id'] for x in outfits} == {
        'runtime-default', 'runtime-office', 'runtime-gala',
        'runtime-office_white', 'runtime-gala_red'}, 'Five runtime outfits required'
    html = (root / 'index.html').read_text()
    # Keep the recording and original capture requirements on the labelled archive.
    # Public installer, primary screenshot, supported pairings and wardrobe stay on the homepage.
    if (root / 'recordings.html').exists():
        assert 'href="./recordings.html"' in html and 'id="principles"' in html
        assert 'id="downloads"' in html and 'id="open-models"' in html
        assert '/releases/tag/v' + m['public_download_version'] in html
        assert interface['version'] in html and interface['build'] in html
        for item in [interface] + outfits + [p for p in m['combinations'] if p['id'] in ('chatgpt-deepseek','deepseek-codex')]:
            assert 'src="./' + item['path'] + '"' in html
        archive = (root / 'recordings.html').read_text()
        assert 'Archive · 历史资料' in archive and 'name="robots" content="noindex"' in archive
        html += '\n' + archive
    document = Images()
    document.feed(html)
    images = {x['src'].removeprefix('./'): x for x in document.images}
    assert len(images) == len(document.images), 'Duplicate media entry'
    combinations = m.get('combinations', [])
    assert {x['id'] for x in combinations} >= {
        'chatgpt-deepseek', 'chatgpt-claude', 'deepseek-codex', 'claude-codex'
    }, 'Required real service combinations missing'
    for item in combinations:
        assert item['kind'] == 'REAL_MACOS_WINDOW_CAPTURE'
        assert item['version'] == interface['version'] and item['build'] == interface['build']
        assert item['source_commit'] == interface['source_commit']
        assert item['privacy_review'] and item['state']
    team = m.get('ai_team', [])
    if tuple(int(v) for v in interface['version'].split('.')) >= (1, 0, 12):
        assert team, 'Current AI Team setup and saved group screenshots required'
    if team:
        assert [x['id'] for x in team] == ['team-setup', 'team-group']
        for item in team:
            assert all(item[k] == interface[k] for k in ['version', 'build', 'source_commit'])
            assert item['privacy_review']
        assert team[1]['kind'] == 'REAL_MACOS_WINDOW_DETAIL' and team[1]['state'] == 'READONLY_SYNTHETIC_HISTORY'
    for item in [interface] + outfits + combinations + team:
        path = (root / item['path']).resolve()
        assert path.is_relative_to(root) and path.is_file()
        data = path.read_bytes()
        assert hashlib.sha256(data).hexdigest() == item['sha256'], item['path']
        assert data[:8] == b'\x89PNG\r\n\x1a\n'
        assert struct.unpack('>II', data[16:24]) == (item['width'], item['height'])
        image = images[item['path']]
        assert image.get('alt') and int(image['width']) == item['width']
        assert int(image['height']) == item['height']
    assert interface['version'] in html and interface['build'] in html
    assert '/releases/tag/v' + m['public_download_version'] in html
    if 'demo' in m:
        demo = m['demo']
        versions = demo['versions']
        series = demo.get('kind') == 'ENGINEERING_CASE_SERIES'
        if series:
            assert demo['status'] == 'ENGINEERING_PREVIEW' and 'Engineering preview' in html
            assert [v['case'] for v in versions] == ['report']*2 + ['website']*2 + ['debate']*2
            assert [v['narration'] for v in versions] == ['en-US', 'zh-CN'] * 3
            assert len({v['poster_sha256'] for v in versions}) == 6
            assert [i['film_id'] for i in demo['review_stills']] == ['website-en', 'report-zh']
            for still in demo['review_stills']:
                f = (root / still['path']).resolve()
                assert f.is_relative_to(root) and hashlib.sha256(f.read_bytes()).hexdigest() == still['sha256']
                tag = images[still['path']]
                assert tag['alt'] and still['privacy_review']
                assert (int(tag['width']), int(tag['height'])) == (still['width'], still['height'])

            assert not demo.get('recording_release') and 'installer_sha256' not in demo
            if (m.get('public_download_status') == 'PUBLIC_PRERELEASE'
                    or demo['base_source_commit'] == 'b302adf80144e00ce3c9b0bfbbbe31925b870049'):
                assert (demo['base_version'], demo['base_build'], demo['base_source_commit']) == (
                    '1.0.19', '101.67', 'b302adf80144e00ce3c9b0bfbbbe31925b870049')
                assert 'data-recorded-version="1.0.19" data-recorded-build="101.67"' in html
                assert '历史工程版实录' in html
            else:
                assert all(demo['base_' + k] == interface[k] for k in ('version', 'build', 'source_commit'))
            evidence_path = (root / demo['evidence']).resolve()
            assert evidence_path.is_relative_to(root)
            evidence_bytes = evidence_path.read_bytes()
            assert hashlib.sha256(evidence_bytes).hexdigest() == demo['evidence_sha256']
            assert './' + demo['evidence'] + '?film=' + demo['evidence_sha256'][:12] in html
            record = json.loads(evidence_bytes)
            assert record['status'] == demo['status']
            assert [(v['id'], v['sha256']) for v in record['films']] == [(v['id'], v['sha256']) for v in versions]
            assert all(v['sources'] and v['segments'] and v['recorded_frames'] > 0 for v in record['films'])
        else:
            assert [v['narration'] for v in versions] == ['en-US', 'zh-CN']
        assert len(document.videos) == len(document.sources) == len(versions)
        assert len({v['sha256'] for v in versions}) == len(versions)
        if demo.get('recording_release'):
            history = root.parent / 'docs/release-1.0/history'
            record_path = history / ('TWOS-' + demo['version'] + '-release.json')
            assert record_path.resolve().is_relative_to(history.resolve())
            assert record_path == root.parent / demo['recording_release']
            record = json.loads(record_path.read_text())
            assert all(record[k] == demo[k] for k in ('version', 'build', 'source_commit'))
            archived = {v['narration']: v['sha256'] for v in record['demo']['versions']}
            assert archived == {v['narration']: v['sha256'] for v in versions}
            assert 'Recorded with TWOS ' + demo['version'] in html
        elif not series:
            assert all(demo[key] == interface[key] for key in ('version', 'build', 'source_commit'))
        poster = (root / demo['poster']).resolve()
        assert poster.is_relative_to(root) and hashlib.sha256(poster.read_bytes()).hexdigest() == demo['poster_sha256']
        for video, source, version in zip(document.videos, document.sources, versions):
            assert 'controls' in video and 'playsinline' in video and 'autoplay' not in video
            poster_path = version.get('poster', demo['poster'])
            poster_hash = version.get('poster_sha256', demo['poster_sha256'])
            version_poster = (root / poster_path).resolve()
            assert version_poster.is_relative_to(root) and hashlib.sha256(version_poster.read_bytes()).hexdigest() == poster_hash
            assert video['poster'] == './' + poster_path + '?film=' + poster_hash[:12]
            if series:
                assert [tr['language'] for tr in version['caption_files']] == ['en', 'zh-CN']
                assert version['default_caption'] == ('en' if version['narration'] == 'en-US' else 'zh-CN')
                assert version['chapters'] and all(0 <= c['at'] < version['seconds'] for c in version['chapters'])
                for tr in [*version['caption_files'], version['translation_srt']]:
                    sub = (root / tr['path']).resolve()
                    assert sub.is_relative_to(root) and hashlib.sha256(sub.read_bytes()).hexdigest() == tr['sha256']
                    if tr.get('language') != version['default_caption']:
                        assert './' + tr['path'] + '?film=' + tr['sha256'][:12] in html
            if series or demo.get('kind') == 'LOCALIZED_CASE_FILMS':
                assert version['narration'] == version['interface_language'] == version['case_input_and_output_language']
            assert version['url_suffix'] == '?film=' + version['sha256'][:12]
            assert source == {'src': './' + version['path'] + version['url_suffix'], 'type': 'video/mp4'}
            assert version['captions'] == ['en', 'zh-CN'] and demo['audio']
            file = (root / version['path']).resolve()
            assert file.is_relative_to(root) and file.stat().st_size == version['bytes']
            assert hashlib.sha256(file.read_bytes()).hexdigest() == version['sha256']
            assert any(link['href'] == source['src'] and link.get('download') == version['download_as'] for link in document.links)
    if m.get('public_download_status') == 'PUBLIC_PRERELEASE':
        rc = m['release_candidate']
        repo = 'https://github.com/loseyourself1978-blip/tianma-work-os'
        tag = m['public_download_tag']
        assert rc['tag'] == tag and tag.startswith('v' + interface['version'] + '-rc.')
        assert m['workflow_acceptance'] == 'NOT_APPROVED'
        assert m['public_download_version'] == rc['version'] == interface['version']
        assert m['public_download_build'] == rc['build'] == interface['build']
        assert m['public_source_commit'] == rc['source_commit'] == interface['source_commit']
        assert m['public_artifact_sha256'] == rc['installer_sha256'] == interface['installer_sha256']
        assert m['public_asset_id'] == rc['asset_id'] and m['public_asset_id'] > 0
        assert rc['release_url'] == repo + '/releases/tag/' + tag
        assert rc['download_url'] == repo + '/releases/download/' + tag + '/Tianma-Work-OS-' + rc['version'] + '.dmg'
        assert m['public_download_url'] == rc['download_url']
        links = [x['href'] for x in document.links]
        assert all(k in links for k in (repo, repo + '/tree/' + tag, rc['release_url']))
        check_download(document, html, rc["version"], rc["build"], rc["download_url"])
        assert all(str(rc[k]) in html for k in ('installer_sha256', 'asset_id', 'source_commit'))
        assert len(rc['screenshots']) == 2
        for item in [interface, *team, *combinations, *rc['screenshots']]:
            assert item['installer_sha256'] == rc['installer_sha256']
            assert item['privacy_review'] and all(item[k] == rc[k] for k in ('version', 'build', 'source_commit'))
            image = images[item['path']]
            path = (root / item['path']).resolve()
            assert path.is_relative_to(root) and image.get('alt')
            data = path.read_bytes()
            assert hashlib.sha256(data).hexdigest() == item['sha256']
            assert struct.unpack('>II', data[16:24]) == (int(image['width']), int(image['height']))
    elif interface['status'] == 'CANDIDATE_PREVIEW':
        assert 'candidate preview' in html.lower() and 'not yet a public release' in html
    else:
        release = json.loads((root.parent / 'docs/release-1.0/release.json').read_text())
        assert release['version'] == m['public_download_version'] == interface['version']
        assert release['build'] == m['public_download_build'] == interface['build']
        assert release['source_commit'] == interface['source_commit']
        assert release['sha256'] == m['public_artifact_sha256']
        assert release['github_release'] == m['public_download_url']
        check_download(document, html, release["version"], release["build"], release["github_release"])
        assert m['nyra']['source_commit'] == release['embedded_nyra_source_commit']
        assert m['nyra']['version'] == release['embedded_nyra_version']
        assert m['nyra']['build'] == release['embedded_nyra_build']
    print(json.dumps({'result': 'STATIC_PASS', 'interface': args.interface_version,
                      'build': args.interface_build, 'outfits': len(outfits),
                      'images': len(images), 'combinations': len(combinations), 'gui_verified': False}))


if __name__ == '__main__':
    main()
