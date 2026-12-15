// The deployed React app mounts the navigation asynchronously.
function addGitHubLink() {
  const download = document.querySelector('.nav .pill')
  if (!download) return

  observer.disconnect()
  const link = document.createElement('a')
  link.className = 'github'
  link.href = 'https://github.com/yepyeel/wdrop'
  link.target = '_blank'
  link.rel = 'noopener noreferrer'
  link.innerHTML = `
    <svg aria-hidden="true" width="18" height="18" viewBox="0 0 16 16" fill="currentColor">
      <path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38v-1.49c-2.23.48-2.7-.95-2.7-.95-.36-.92-.89-1.17-.89-1.17-.73-.5.06-.49.06-.49.8.06 1.22.83 1.22.83.72 1.22 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.22 2.2.82a7.65 7.65 0 0 1 4 0c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.28.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.74.54 1.49v2.19c0 .21.15.46.55.38A8 8 0 0 0 8 0Z"/>
    </svg>
    <span class="github-label" lang="en">View on GitHub</span>
    <span class="github-label" lang="zh-Hans">在 GitHub 上查看</span>`
  download.before(link)
  loadStars(link)
}

async function loadStars(link) {
  try {
    const response = await fetch('https://api.github.com/repos/yepyeel/wdrop')
    if (!response.ok) return
    const { stargazers_count: count } = await response.json()
    if (!Number.isSafeInteger(count) || count < 100) return

    const stars = document.createElement('span')
    stars.className = 'github-stars'
    stars.textContent = `★ ${count}`
    link.append(stars)
  } catch {
    // The repository link remains usable offline or when GitHub is unavailable.
  }
}

const observer = new MutationObserver(addGitHubLink)
observer.observe(document.getElementById('root'), { childList: true })
addGitHubLink()
