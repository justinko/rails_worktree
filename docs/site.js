// Sample checkout identities for /code/shop, /code/checkout and /code/receipts.
const identities = { main: null, checkout: "checkout_1d38a909", receipts: "receipts_638b5017" }

function showWorktree(name) {
  const id = identities[name]
  const suffix = id ? "_" + id : ""
  const subdomain = id ? id.replaceAll("_", "-") + "." : ""

  document.querySelector("#folder").textContent = "/code/" + (id ? name : "shop")
  document.querySelector("#postgres").textContent = `shop${suffix}_development`
  document.querySelector("#redis").textContent = `shop_${id || "main"}_development:*`
  document.querySelector("#portless").textContent = `http://${subdomain}shop.localhost:1355`
  document.querySelector("#session").textContent = "_shop_session" + suffix
  document.querySelector("#queue").textContent = `shop_${id || "main"}_development_default`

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
