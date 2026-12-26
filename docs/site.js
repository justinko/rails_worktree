// Railtree defaults for the sample paths under /code with services: [vite].
const worktrees = {
  main: { id: null, port: 3000, vite: 10559 },
  checkout: { id: "checkout_1d38a909", port: 22553, vite: 27879 },
  receipts: { id: "receipts_638b5017", port: 24391, vite: 10899 }
}

// Keep the checkout identity together when a value wraps on narrow screens.
function showValue(selector, prefix, suffix) {
  document.querySelector(selector).replaceChildren(prefix, document.createElement("wbr"), suffix)
}

function showWorktree(name) {
  const { id, port, vite } = worktrees[name]
  const suffix = id ? "_" + id : ""
  const scope = `shop_${id || "main"}`
  const host = id ? id.replaceAll("_", "-") : "localhost"

  document.querySelector("#folder").textContent = "/code/" + (id ? name : "shop")
  document.querySelector("#postgres").textContent = `shop${suffix}_development`
  showValue("#redis", scope, "_development:*")
  showValue("#rails-url", `http://${host}`, id ? `.shop.localhost:${port}` : `:${port}`)
  document.querySelector("#vite-port").textContent = vite
  document.querySelector("#session").textContent = "_shop_session" + suffix
  showValue("#queue", scope, "_development_default")

  const track = document.querySelector(".tracks ." + name)
  track.parentElement.append(track)
}

const stops = document.querySelector(".stops")
stops.addEventListener("change", event => showWorktree(event.target.value))
window.addEventListener("pageshow", () => showWorktree(stops.querySelector(":checked").value))

for (const snippet of document.querySelectorAll(".snippet")) {
  const code = snippet.querySelector("code")
  const button = document.createElement("button")
  button.type = "button"
  button.className = "copy"
  button.setAttribute("aria-label", "Copy " + code.textContent.split("\n")[0])
  button.innerHTML = '<svg aria-hidden="true"><use href="#copy"/></svg>'
  const status = document.createElement("span")
  status.setAttribute("role", "status")
  snippet.append(button, status)

  let timer
  button.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(code.textContent)
      status.textContent = "Copied!"
    } catch {
      window.getSelection().selectAllChildren(code)
      status.textContent = "Selected for manual copy"
    }
    clearTimeout(timer)
    timer = setTimeout(() => { status.textContent = "" }, 2200)
  })
}
