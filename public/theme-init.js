try {
  var t = localStorage.getItem("ca:theme");
  t = t ? JSON.parse(t) : null;
  var dark = t ? t === "dark" : window.matchMedia("(prefers-color-scheme: dark)").matches;
  document.documentElement.classList.toggle("dark", dark);
} catch (e) {}
